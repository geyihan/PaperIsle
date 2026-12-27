import SwiftUI
import os
import IsleCore
import Testing
@testable import PaperIsle

@Suite("同步详情、跨进程改稿与中断核对", .serialized)
@MainActor
struct OmniSyncPageTests {
    private typealias Page = OmniSyncPage
    private typealias Host = OmniActionFixture

    private enum Sample {
        static let first = "taskA", second = "taskB", gone = "taskC"
        static let old = "原清单", new = "当前清单", other = "台账"
        static let local = "本机修改"
        static let day = PlanPolicy.calendar.startOfDay(for: Host.start)
        static let next = PlanPolicy.calendar.date(byAdding: .day, value: 1, to: day)
        static let later = PlanPolicy.calendar.date(byAdding: .day, value: 2, to: day)
        static let tooLong = String(repeating: "测", count: PlannerLayout.filterLimit + OmniWritePolicy.one)
        static let token = Data(UUID().uuidString.utf8)
        static let shift = TimeInterval(3_600)
        static let waitingTag = "wait"
        static let newReceipt = Data(#"{"id":"new"}"#.utf8)
        static let beforeDispatch: [AwaitPhase] = [.creating, .completing]
    }

    @Test func differentTabsUseOneRevisionAndRefreshOnlyOnNewEvidence() throws {
        let tomorrow = try #require(Sample.next), later = try #require(Sample.later)
        let original = PlanItem(title: Sample.old, origin: .omniFocus, planned: tomorrow,
                                remoteID: Sample.first, remotePlan: Sample.day)
        var current = original
        current.title = Sample.new
        current.planned = later
        current.remotePlan = later
        var local = original
        local.id = UUID()
        local.remoteID = Sample.second
        local.title = Sample.other
        var missing = local
        missing.id = UUID()
        missing.missing = true
        missing.remoteID = Sample.gone
        let items = [current, local, missing]
        let changes = try OmniSyncChanges.make(before: [original, local, missing], beforeCatalog: nil,
            after: items, afterCatalog: nil, firstRead: false, at: Host.start)
        let batch = OmniSyncActivity.Batch(id: UUID(), source: .automatic, changes: changes)
        let version = UUID()
        func request(_ tab: Page.Tab, _ query: String = "", version: UUID) -> Page.Request {
            Page.Request(revision: version, batch: batch.id, zone: .current, tab: tab, kind: nil, query: query)
        }
        var page = try Page(request(.changes, version: version), items: items, catalog: nil, batch: batch, cache: nil)
        #expect(Page.Tab.allCases.allSatisfy { page.count($0) == 1 })
        #expect(page.rows.first?.title == Sample.new)
        for (tab, query, id) in [(Page.Tab.conflicts, Sample.old, original.id),
                                 (.differences, Sample.other, local.id), (.missing, Sample.other, missing.id)] {
            page = try Page(request(tab, query, version: version), items: items, catalog: nil, batch: batch, cache: page)
            #expect(page.rows.count == 1 && page.rows.first?.itemID == id)
            #expect(page.rows.first?.missing == (tab == .missing))
        }
        let search = request(.conflicts, Sample.tooLong, version: version)
        #expect(throws: Problem.self) { try Page(search, items: items, catalog: nil, batch: batch, cache: page) }
        #expect(throws: Problem.self) { try Page(page.request, items: items, catalog: nil, batch: nil, cache: page) }
        local.planned = local.remotePlan
        let fresh = try Page(request(.differences, version: UUID()), items: [current, local],
                             catalog: nil, batch: batch, cache: page)
        #expect(fresh.rows.isEmpty && fresh.count(.missing) == .zero && fresh.count(.conflicts) == 1)
        var wrongZone = original
        wrongZone.planned = tomorrow.addingTimeInterval(Sample.shift)
        let travel = try OmniSyncChanges.make(before: [wrongZone], beforeCatalog: nil, after: [current],
            afterCatalog: nil, firstRead: false, at: Host.start)
        #expect(travel.rows.first?.scheduleConflict == false)
    }

    @Test func changedPlanDuringQueueCannotSendAnEditOrOverwritePeer() async throws {
        try await Host.isolated { store, sync, item in
            let url = store.reportHome.appending(path: PlanArchivePolicy.file)
            let before = try Data(contentsOf: url)
            let peer = PlanStore(home: store.reportHome)
            var edited = item
            edited.note = Sample.local
            try peer.save(edited, replacing: item)
            let replacement = try Data(contentsOf: url)
            try before.write(to: url, options: .atomic)
            var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items,
                                          version: store.generation)
            draft.values.title = Sample.new
            let writer = OmniTaskWriter { _ in
                Issue.record("过期写入到达宿主")
                throw PlanPolicy.invalid
            }
            do {
                _ = try await OmniAutomation.checkingBeforeDispatch({
                    try replacement.write(to: url, options: .atomic)
                }) {
                    try await OmniWriteback().apply(draft, store: store, sync: sync, preferences: { Host.enabled },
                                                    writer: writer, reader: Host.reader([]), links: { [] })
                }
                Issue.record("未拒绝排队期间发生的外部改稿")
            } catch is TaskNotCreated {}
            #expect(try Data(contentsOf: url) == replacement)
            #expect(try OmniWriteCheckpoint(home: store.reportHome).pending() == nil)
            #expect(!sync.requiresRefresh)
            await #expect(throws: Problem.self) { try await store.monitorRevision(store.generation) }
            store.reload()
            #expect(store.items.first?.note == Sample.local)
        }
    }

    @Test(arguments: Sample.beforeDispatch)
    func peerChangeStopsEachStageOfCreateAndComplete(_ phase: AwaitPhase) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home), settings = ActionPreferences(home: home)
        var rules = settings.values
        rules.rules.waitingTag = Sample.waitingTag
        try settings.save(rules)
        let checkpoint = OmniWriteCheckpoint(home: home)
        let sync = OmniRefreshController(checkpoint: checkpoint) { _ in throw PlanPolicy.invalid }
        sync.configure(Host.enabled, foreground: true, blocked: true)
        defer { sync.stop() }
        let journal = AwaitJournal(home: home)
        let sent = OSAllocatedUnfairLock(initialState: Int.zero)
        let reader = OmniPlanReader { try CompleteAwaitTests.snapshot(sent.withLock { $0 }) }
        try store.mergeSnapshot(try await reader.readSnapshot(), links: [])
        let item = try #require(store.items.first)
        let original = home.appending(path: PlanArchivePolicy.file)
        let prior = try Data(contentsOf: original)
        let peer = PlanStore(home: home)
        var updated = item
        updated.note = Sample.local
        try peer.save(updated, replacing: item)
        let bytes = try Data(contentsOf: original)
        try prior.write(to: original, options: .atomic)
        let operation = AwaitOperation(store: store, sync: sync, journal: journal, settings: settings,
            reader: reader, transport: { _ in
                sent.withLock { $0 += OmniWritePolicy.one }
                return Sample.newReceipt
            }, preferences: { Host.enabled }, links: { [] }, available: { _ in true })
        await #expect(throws: (any Error).self) {
            try await OmniAutomation.checkingBeforeDispatch({
                if try journal.read().pending?.phase == phase { try bytes.write(to: original, options: .atomic) }
            }) {
                try await operation.start(item: item, title: CompleteAwaitTests.title, tag: Sample.waitingTag,
                                          follow: CompleteAwaitTests.follow, attach: false, version: store.generation,
                                          permit: sync.permit)
            }
        }
        let count = sent.withLock { $0 }
        let pending = try journal.read().pending
        #expect(try Data(contentsOf: original) == bytes)
        if phase == .creating {
            #expect(count == .zero && pending == nil && !sync.requiresRefresh)
            #expect(try checkpoint.pending() == nil)
        } else {
            #expect(count == OmniWritePolicy.one && pending?.phase == .completing && sync.requiresRefresh)
            #expect(try checkpoint.pending() != nil)
        }
    }

    @Test func unavailablePlanFieldCannotEraseOverridesOrMasqueradeAsClear() async throws {
        try await Host.isolated { store, _, item in
            let later = try #require(Sample.later)
            var moved = item
            moved.planned = later
            moved.plannedClock = PlanClock(hour: 9, minute: .zero)
            try store.save(moved, replacing: item, reason: Sample.local)
            let version = store.generation
            let snapshot = try await Host.reader([Host.row.replacingOccurrences(
                of: "\"planned\":\(Host.revision)", with: "\"planned\":null")]).readSnapshot()
            var unsupported = snapshot.catalog
            unsupported.capabilities = .init(planned: false)
            let degraded = OmniSnapshot(items: snapshot.items, catalog: unsupported)
            #expect(throws: Problem.self) { try store.mergeSnapshot(degraded, links: []) }
            try store.checkRevision(version)
            let reopened = PlanStore(home: store.reportHome)
            let earliest = try #require(reopened.items.first)
            #expect(earliest.planned == later && earliest.plannedClock == moved.plannedClock)
            // The same response with explicit support is a legitimate clear.
            try store.mergeSnapshot(snapshot, links: [])
            let cleared = try #require(store.items.first)
            #expect(cleared.planned == nil && cleared.plannedClock == nil)
            let changes = try OmniSyncChanges.make(before: [earliest], beforeCatalog: reopened.catalog,
                after: [cleared], afterCatalog: unsupported, firstRead: false, at: Host.start)
            #expect(changes.rows.isEmpty)
            try store.mergeSnapshot(degraded, links: [])
        }
    }

    @Test func sheetsRenderWithoutStartingHostOperations() async throws {
        try await SOPFixture.run { model, _ in
            let store = model.plans
            try store.mergeSnapshot(try await Host.reader([Host.row]).readSnapshot(), links: [])
            let item = try #require(store.items.first)
            let detail = try OmniSyncRecovery(token: Sample.token, operation: .batch, items: [item])
            let version = store.generation
            for scheme in [ColorScheme.light, .dark] {
                let view = OmniSyncDetailView(model: model).environment(\.colorScheme, scheme)
                let host = NSHostingView(rootView: view)
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize == CGSize(width: OmniSyncUI.width, height: OmniSyncUI.height))
                for pending in [true, false] {
                    let recovery = OmniSyncRecoveryView(review: detail, pending: pending, store: store)
                    let sheet = NSHostingView(rootView: recovery.environment(\.colorScheme, scheme))
                    sheet.layoutSubtreeIfNeeded()
                    #expect(sheet.fittingSize.width <= OmniSyncUI.width && sheet.fittingSize.height <= OmniSyncUI.height)
                }
            }
            #expect(store.generation == version && model.omniRefresh.reading == nil && !model.omniWrites.busy)
        }
    }
}
