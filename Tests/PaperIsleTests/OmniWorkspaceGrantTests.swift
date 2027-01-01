import Foundation
import IsleCore
import os
import Testing
@testable import IsleStorage
@testable import PaperIsle

@Suite("OmniFocus 跨进程许可与合并保护", .serialized)
@MainActor
struct OmniWorkspaceGrantTests {
    private typealias F = OmniActionFixture
    private enum Sample {
        static let empty = Data(#"{"folderCount":0,"folders":[],"projectCount":0,"projects":[],"tagCount":0,"tags":[],"count":0,"items":[]}"#.utf8)
        static let receipt = Data(#"{"id":"item"}"#.utf8)
        static let statuses = Data(#"{"items":[{"id":"item","status":"completed"}]}"#.utf8)
        static let note = Data(#"{"id":"item","kind":"view","body":"模拟内容"}"#.utf8)
        static let id = "item"
        static let client = "隔离授权验证"
        static let rename = "模拟编辑"
        static let one = 1
        static let malformed = [
            #"{"enabled":["omniFocus"],"refresh":0,"omniGrant":null}"#,
            #"{"enabled":["omniFocus"],"refresh":0,"omniGrant":"broken"}"#,
            #"{"enabled":["omniFocus"],"refresh":0,"omniGrant":false}"#,
            #"{"enabled":[],"refresh":0,"omniGrant":"11111111-1111-1111-1111-111111111111"}"#
        ]
    }

    private func isolated(_ preferences: ExtensionPreferences,
                          run: (WorkspaceFiles, WorkspacePlanner) async throws -> Void) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        try LocalState(extensions: preferences).save(to: files.settings)
        let planner = WorkspacePlanner(home: home, read: { _ in
            Issue.record("未授权的读取")
            throw PlanPolicy.invalid
        }, canAccess: { true })
        let sync = planner.omniRefresh
        defer { sync.stop() }
        sync.configure(preferences, foreground: false, blocked: true)
        try await run(files, planner)
    }

    private func draft(in files: WorkspaceFiles) -> TaskDraft {
        let document = Document(title: Sample.rename, body: Sample.rename)
        let library = Library(id: UUID(), name: Sample.client, revision: UUID(),
                              root: files.myLibrary, documents: [document])
        return TaskDraft(entry: Entry(library: library, mode: .local, doc: document), anchor: nil)
    }

    @Test func staleWorkspaceCannotReadOrResaveRevokedSettings() async throws {
        try await SOPFixture.run { model, _ in
            let original = model.plans.generation
            let file = model.files.settings
            var settings = try LocalState.read(from: file)
            settings.extensions?.set(.omniFocus, enabled: false)
            try settings.save(to: file)
            let saved = try Data(contentsOf: file)
            await #expect(throws: Problem.self) {
                try await model.readOmni(.manual, reader: OmniPlanReader {
                    Issue.record("旧工作区在撤权后读取了宿主")
                    return Sample.empty
                })
            }
            #expect(model.omniEnabled && model.plans.generation == original)
            model.update { $0.serif.toggle() }
            #expect(model.errorMessage == ExtensionPreferences.changed.message)
            #expect(try Data(contentsOf: file) == saved)
        }
    }

    @Test func regrantInvalidatesOtherProcessEvenWithIdenticalChoices() async throws {
        try await SOPFixture.run { model, _ in
            let files = model.files
            let previous = model.extensions
            let peer = OmniAutomation.Permit(settingsHome: files.home, settings: previous)
            try peer.checkSettings()
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            let active = model.extensions
            #expect(active.enabled == previous.enabled && active.refresh == previous.refresh)
            #expect(!previous.sameOmniSettings(as: active) && peer.current)
            #expect(throws: Problem.self) { try peer.checkSettings() }
            let current = model.omniRefresh.permit
            try model.configureExtensions { $0.set(.appleIntelligence, enabled: true) }
            model.update { $0.serif.toggle() }
            try current.checkSettings()
            #expect(current.current && current.identity == model.omniRefresh.permit.identity)
            let result = try await model.readOmni(.manual, reader: F.reader([F.row]))
            #expect(result.tasks == Sample.one)
        }
    }

    @Test func invalidGrantDoesNotEnableExtension() throws {
        for json in Sample.malformed {
            let decoded = try JSONDecoder().decode(ExtensionPreferences.self, from: Data(json.utf8))
            #expect(decoded == ExtensionPreferences())
        }
    }

    @Test func queuedRevocationStopsManualReadBeforeTransport() async throws {
        let options = F.enabled
        try await isolated(options) { files, planner in
            let original = planner.plans.generation
            let reader = OmniPlanReader {
                Issue.record("撤权后仍发送手动读取")
                return Sample.empty
            }
            await #expect(throws: Problem.self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    try LocalState().save(to: files.settings)
                }) {
                    try await OmniPlanSync.run(.manual, store: planner.plans, preferences: { options },
                        reader: reader, permit: planner.omniRefresh.permit, links: { [] })
                }
            }
            #expect(planner.plans.generation == original && planner.plans.lastSync == nil)
        }
    }

    @Test func revokedWriteIsOnlyPendingIfAlreadySent() async throws {
        let options = F.enabled
        for sent in [false, true] {
            try await isolated(options) { files, planner in
                let store = planner.plans, sync = planner.omniRefresh
                try store.mergeSnapshot(try await F.reader([F.row]).readSnapshot(), links: [])
                let item = try #require(store.items.first)
                let version = store.generation
                var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items, version: version)
                draft.values.title = Sample.rename
                let writer = OmniTaskWriter { _ in
                    #expect(sent)
                    try LocalState().save(to: files.settings)
                    return Sample.receipt
                }
                let reader = OmniPlanReader {
                    Issue.record("撤权后仍读取了宿主")
                    return Sample.empty
                }
                @MainActor func apply() async throws -> OmniWriteback.Outcome {
                    try await planner.omniWrites.apply(draft, store: store, sync: sync, preferences: { options },
                                                       writer: writer, reader: reader, links: { [] })
                }
                if sent {
                    guard case .needsRefresh = try await apply() else {
                        Issue.record("撤权后丢失待核对状态")
                        return
                    }
                } else {
                    await #expect(throws: TaskNotCreated.self) {
                        try await OmniAutomation.checkingBeforeDispatch({
                            try LocalState().save(to: files.settings)
                        }) { try await apply() }
                    }
                }
                #expect(sync.requiresRefresh == sent && store.generation == version)
                let token = try OmniWriteCheckpoint(home: files.home).pending()
                #expect((token != nil) == sent && store.items == [item])
            }
        }
    }

    @Test func revokeAfterReadBeforeMergePreservesPreviousSnapshot() async throws {
        let options = F.enabled
        try await isolated(options) { files, planner in
            let store = planner.plans
            try store.mergeSnapshot(try await F.reader([F.row]).readSnapshot(), links: [])
            let version = store.generation
            await #expect(throws: Problem.self) {
                try await OmniPlanSync.run(.manual, store: store, preferences: { options },
                    reader: F.reader([]), verifyingWrite: true, permit: planner.omniRefresh.permit, links: {
                        try LocalState().save(to: files.settings)
                        return []
                    })
            }
            #expect(store.generation == version && store.items.first?.missing == false)
            #expect(PlanStore(home: files.home).items == store.items)
        }
    }

    @Test func matchingProbeCannotHideDiskPermissionChange() async throws {
        var configured = F.enabled
        try configured.setRefresh(.five)
        let options = configured
        try await isolated(options) { files, planner in
            let store = planner.plans, sync = planner.omniRefresh
            try store.mergeSnapshot(try await F.reader([F.row]).readSnapshot(), links: [])
            let original = store.generation
            sync.polling.record(original)
            let hint = OmniPollingHint(tasks: Sample.one, projects: .zero, folders: .zero, tags: .zero,
                                       modified: F.revision, inbox: Sample.one)
            let catalog = try #require(store.catalog)
            #expect(hint.matches(catalog, inboxCount: Sample.one))
            await #expect(throws: Problem.self) {
                try await OmniPlanSync.run(.automatic, store: store, preferences: { options },
                    reader: F.reader([]), permit: sync.permit, polling: sync.polling, probe: {
                        try LocalState(extensions: F.enabled).save(to: files.settings)
                        return hint
                    }, links: { [] })
            }
            #expect(store.generation == original)
        }
    }

    @Test func lostReservationStopsDispatchAndReadbackCommit() async throws {
        let options = F.enabled
        try await isolated(options) { _, planner in
            let permit = planner.omniRefresh.permit, store = planner.plans
            let original = store.generation
            let held = OSAllocatedUnfairLock(initialState: false)
            permit.setWriteCheck {
                guard held.withLock({ $0 }) else { throw PlanPolicy.invalid }
            }
            defer { permit.setWriteCheck(nil) }
            await #expect(throws: TaskNotCreated.self) {
                try await permit.scoped {
                    try await OmniAutomation.perform(.taskWrite) {
                        Issue.record("占位失效后仍写入")
                        return Sample.receipt
                    }
                }
            }
            held.withLock { $0 = true }
            let reader = OmniPlanReader {
                held.withLock { $0 = false }
                return Sample.empty
            }
            await #expect(throws: Problem.self) {
                try await OmniPlanSync.run(.manual, store: store, preferences: { options }, reader: reader,
                                           verifyingWrite: true, permit: permit, links: { [] })
            }
            #expect(store.generation == original)
        }
    }

    @Test func revokeDuringLinkRefreshAndRecoveryCannotChangeLocalLinks() async throws {
        for recovering in [false, true] {
            try await isolated(F.enabled) { files, planner in
                let store = planner.taskLinks
                let id = UUID(), key = EntryKey(library: UUID(), document: UUID())
                try store.reserve(id: id, key: key, anchor: nil, title: Sample.rename)
                if !recovering { try store.bind(id: id, remoteID: Sample.id) }
                let original = try #require(store.items.first)
                let calls = OSAllocatedUnfairLock(initialState: Int.zero)
                let bridge = OmniFocusBridge { _ in
                    calls.withLock { $0 += Sample.one }
                    try LocalState().save(to: files.settings)
                    return Sample.statuses
                }
                let transfer = TaskTransfer(store: store, destination: bridge,
                    authorization: { planner.omniRefresh.permit }, canAccess: { true })
                let url = try TaskLinkPolicy.remoteURL(Sample.id)
                await #expect(throws: Problem.self) {
                    if recovering { try await transfer.recover(original, pasted: url.absoluteString) }
                    else { try await transfer.refresh(key) }
                }
                #expect(calls.withLock { $0 } == Sample.one && !transfer.busy)
                #expect(store.items == [original] && TaskLinkStore(home: files.home).items == [original])
            }
        }
    }

    @Test func actualCreationReceiptSurvivesConcurrentRevocation() async throws {
        try await SOPFixture.run { model, entry in
            let files = model.files
            let draft = TaskDraft(entry: entry, anchor: nil)
            let bridge = OmniFocusBridge { _ in
                try LocalState().save(to: files.settings)
                return Sample.receipt
            }
            let transfer = TaskTransfer(store: model.taskLinks, destination: bridge,
                authorization: { model.omniRefresh.permit }, canAccess: { model.omniEnabled })
            try await transfer.submit(draft)
            let saved = try #require(TaskLinkStore(home: files.home).items.first)
            #expect(saved.key == entry.id && saved.remoteID == Sample.id && saved.id == draft.route.id)
            #expect(throws: Problem.self) { try model.omniRefresh.permit.checkSettings() }
        }
    }

    @Test func documentSendSharesLeaseAndDoesNotReplacePendingWrite() async throws {
        try await isolated(F.enabled) { files, planner in
            let checkpoint = OmniWriteCheckpoint(home: files.home)
            let store = planner.taskLinks, request = draft(in: files)
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let bridge = OmniFocusBridge { _ in
                calls.withLock { $0 += Sample.one }
                #expect(throws: Problem.self) { _ = try checkpoint.acquire() }
                return Sample.receipt
            }
            let transfer = TaskTransfer(store: store, destination: bridge,
                authorization: { planner.omniRefresh.permit }, canAccess: { true })
            do {
                let active = try checkpoint.acquire()
                defer { withExtendedLifetime(active) {} }
                await #expect(throws: Problem.self) { try await transfer.submit(request) }
                #expect(store.items.isEmpty && !transfer.busy)
            }
            let pending = try checkpoint.acquire().reserve()
            await #expect(throws: Problem.self) { try await transfer.submit(request) }
            #expect(store.items.isEmpty && calls.withLock { $0 } == .zero)
            #expect(try checkpoint.pending() == pending)
            try checkpoint.acquire().clear(pending)
            try await transfer.submit(request)
            #expect(calls.withLock { $0 } == Sample.one && store.items.first?.remoteID == Sample.id)
            #expect(try checkpoint.acquire().pending() == nil)
        }
    }

    @Test func documentSendRechecksLeaseAfterQueueAndOnlyRemovesOwnReservation() async throws {
        try await isolated(F.enabled) { files, planner in
            let checkpoint = OmniWriteCheckpoint(home: files.home)
            let state = files.home.appending(path: OmniWriteCheckpoint.Policy.file)
            let pending = Data(UUID().uuidString.utf8)
            let store = planner.taskLinks, request = draft(in: files)
            let bridge = OmniFocusBridge { _ in
                Issue.record("发送前未复核另一份待核对记录")
                return Sample.receipt
            }
            let transfer = TaskTransfer(store: store, destination: bridge,
                authorization: { planner.omniRefresh.permit }, canAccess: { true })
            await #expect(throws: TaskNotCreated.self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    try pending.write(to: state, options: .atomic)
                }) { try await transfer.submit(request) }
            }
            #expect(!transfer.busy && store.items.isEmpty && TaskLinkStore(home: files.home).items.isEmpty)
            let retained = try checkpoint.acquire().pending()
            #expect(retained == pending)
        }
    }

    @Test func revokeDuringNoteReadDoesNotDeliverBody() async throws {
        let options = F.enabled
        try await isolated(options) { files, planner in
            let store = planner.plans
            try store.mergeSnapshot(try await F.reader([F.row]).readSnapshot(), links: [])
            let version = store.generation
            let item = try #require(store.items.first)
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            await #expect(throws: Problem.self) {
                try await OmniAction.run(.view, date: nil, item: item, version: version, store: store,
                    sync: planner.omniRefresh, preferences: { options }, transport: { _ in
                        calls.withLock { $0 += Sample.one }
                        try LocalState().save(to: files.settings)
                        return Sample.note
                    }, links: { [] })
            }
            #expect(calls.withLock { $0 } == Sample.one && store.generation == version)
        }
    }

    @Test func staleMCPPreviewCannotPublishButCanStillRevoke() async throws {
        try await SOPFixture.run { model, _ in
            let files = model.files
            let registry = MCPAccess.Registry(home: files.home)
            let client = try registry.issue(name: Sample.client).client
            let choices = MCPPlanAuthorization.Choices(projects: [SOPFixture.project], rights: [.tasks])
            let initial = try MCPPlanAuthorization.load(client: client, registry: registry, home: files.home)
            let fresh = try await initial.prepare(in: model, customerID: nil)
            try await fresh.preview(choices).confirm(in: model)
            let active = try MCPPlanAuthorization.load(client: client, registry: registry, home: files.home)
            let scope = try await active.prepare(in: model, customerID: nil)
            let preview = try scope.preview(choices)
            let snapshot = try #require(try registry.currentPlan(for: client))
            do {
                let held = try SettingsWriteLease.acquire(home: files.home)
                defer { withExtendedLifetime(held) {} }
                await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
                #expect(try registry.currentPlan(for: client) == snapshot)
            }
            try LocalState().save(to: files.settings)
            #expect(model.companionEnabled && scope.permit.current)
            await #expect(throws: Problem.self) { try await active.prepare(in: model, customerID: nil) }
            #expect(throws: Problem.self) { try scope.check(model) }
            #expect(throws: Problem.self) { try scope.preview(choices) }
            await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
            #expect(try registry.currentPlan(for: client) == snapshot)
            let held = try SettingsWriteLease.acquire(home: files.home)
            defer { withExtendedLifetime(held) {} }
            try active.revoke()
            #expect(try registry.currentPlan(for: client) == nil)
        }
    }
}
