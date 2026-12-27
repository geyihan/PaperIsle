import Foundation
import IsleCore
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("会议待同步回执与普通新增共用容量", .serialized)
struct PlanCreationCapacityTests {
    private enum Sample {
        static let title = "合成计划", child = "合成子任务", note = "保留本机说明"
        static let receipt = "sample-receipt", prefix = "sample-task-"
        static let one = OmniWritePolicy.one
        static let context = FocusChildrenScope(filter: PlanFilter(), known: true)
        static let shift: TimeInterval = 60
    }

    private struct LegacyPlan: Encodable {
        let schema = PlanArchivePolicy.legacy
        let preferences = PlanPreferences()
        let items: [PlanItem]
    }

    private func reserve(in store: PlanStore) throws -> EntryKey {
        let key = EntryKey(library: UUID(), document: UUID()), link = UUID()
        let body = MeetingNotePolicy.actions + "\n- [ ] " + Sample.title
        let action = try #require(MeetingActions.parse(body).first)
        let job = try MeetingCreation.reserve(meeting: MeetingFixture.row(), key: key, body: body,
            action: action, task: .remote(linkID: link, remoteID: nil), projectID: nil,
            store: store, home: store.reportHome)
        try store.taskLinks.reserve(id: link, key: key, anchor: nil, title: action.title)
        try job.checkReceipt(Sample.receipt)
        try store.taskLinks.bind(id: link, remoteID: Sample.receipt)
        try job.commit(store: store)
        return key
    }

    // Full-capacity fixtures share the test process with timers and UI tests.
    // Build their data off the main actor. Keep each actual store operation
    // atomic, giving the actor back between independent commits.
    private nonisolated static func snapshot(_ ids: [String]) async -> OmniSnapshot {
        let tasks = ids.map {
            OmniPlanRecord(id: $0, title: Sample.title, project: nil, tags: [], planned: nil,
                           due: nil, completed: nil, status: .open)
        }
        let state = OmniCatalog.CompletionState(repeating: false, past: false, modified: OmniActionFixture.revision)
        var meta = OmniCatalog.TaskMeta()
        meta.completedByChildren = false
        return OmniSnapshot(items: tasks, catalog: .init(folders: [], projects: [], taskIDs: ids, parents: [:],
            tags: [], plannedDates: [:], displayOnly: [],
            completionStates: Dictionary(uniqueKeysWithValues: ids.map { ($0, state) }),
            taskMeta: Dictionary(uniqueKeysWithValues: ids.map { ($0, meta) })))
    }

    private nonisolated static func seedLocalArchive(at home: URL) async throws {
        let plan = LegacyPlan(items: (.zero..<(PlanPolicy.maxItems - Sample.one)).map { _ in
            PlanItem(title: Sample.title)
        })
        try LocalArchiveFile<PlanArchivePolicy>(home: home).publish(JSONEncoder().encode(plan), replacing: nil)
    }

    @Test func finalLocalSlotIsReservedButEditingAndImportRemainPossible() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Self.seedLocalArchive(at: home)
        let store = PlanStore(home: home)
        await Task.yield()
        let parent = try #require(store.items.first)
        let key = try reserve(in: store)
        let capacity = PlanCreationCapacity(plans: store)
        #expect(capacity.local == .zero && capacity.reserved == Sample.one)
        let child = PlanItem(title: Sample.child, localParentID: parent.id)
        for item in [PlanItem(title: Sample.child), child] {
            #expect(throws: Problem.self) { try store.save(item, replacing: nil) }
        }
        var edited = parent
        edited.note = Sample.note
        await Task.yield()
        try store.save(edited, replacing: parent)
        let received = await Self.snapshot([Sample.receipt])
        try store.mergeSnapshot(received, links: store.taskLinks.items)
        #expect(store.items.count == PlanPolicy.maxItems && store.items.contains(edited))
        #expect(store.items.first { $0.remoteID == Sample.receipt }?.key == key)
        #expect(PlanCreationCapacity(plans: store).reserved == .zero)
    }

    @Test func finalRemoteSlotBlocksOrdinaryAndFocusCreatesBeforeTransport() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let ids = (.zero..<(PlanPolicy.maxRemote - Sample.one)).map { Sample.prefix + String($0) }
        let initial = await Self.snapshot(ids)
        try store.mergeSnapshot(initial, links: [], at: Date().addingTimeInterval(-Sample.shift))
        await Task.yield()
        let parent = try #require(store.items.first)
        var ordinary = try OmniEditDraft(target: .create(project: nil), catalog: store.catalog, items: store.items,
                                         version: store.generation)
        ordinary.values.title = Sample.child
        let focus = try FocusChildrenRemote(parent, title: Sample.child, store: store, root: parent, context: Sample.context)
        let before = PlanCreationCapacity(plans: store)
        #expect(before.allows(remote: true))
        #expect(!before.allows(remote: true, additional: Sample.one + Sample.one))
        _ = try reserve(in: store)
        let blocked = PlanCreationCapacity(plans: store)
        #expect(!blocked.allows(remote: true) && blocked.allows(remote: false))
        let sync = OmniRefreshController(checkpoint: .init(home: home)) { _ in throw PlanPolicy.invalid }
        sync.configure(OmniActionFixture.enabled, foreground: true, blocked: true)
        defer { sync.stop() }
        let calls = OSAllocatedUnfairLock(initialState: Int.zero)
        let writer = OmniTaskWriter { _ in
            calls.withLock { $0 += Sample.one }
            throw OmniTaskWriter.uncertain
        }
        for form in [ordinary, focus.draft] {
            _ = try form.change()
            await #expect(throws: Problem.self) {
                try await OmniWriteback().apply(form, store: store, sync: sync, preferences: { OmniActionFixture.enabled },
                    writer: writer, reader: OmniActionFixture.reader([]), links: { store.taskLinks.items })
            }
        }
        #expect(calls.withLock { $0 } == .zero && !sync.requiresRefresh)
        #expect(try OmniWriteCheckpoint(home: home).pending() == nil)
        let received = await Self.snapshot(ids + [Sample.receipt])
        try store.mergeSnapshot(received, links: store.taskLinks.items)
        let imported = PlanCreationCapacity(plans: store)
        #expect(imported.reserved == .zero && imported.local == blocked.local && imported.remote == .zero)
    }
}
