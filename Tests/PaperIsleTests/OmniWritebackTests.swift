import Foundation
import IsleCore
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("OmniFocus 写回草稿和提交后核对")
struct OmniWritebackTests {
    private enum Sample {
        static let project = "project", other = "other", tag = "follow", check = "check", unused = "unused"
        static let root = "root", branch = "branch", leaf = "leaf", done = "done", dropped = "dropped"
        static let protected = "protected", inbox = "inbox", created = "created"
        static let edited = "核实交付内容", note = "仅在本机保留的备注"
        static let planned = Date(timeIntervalSince1970: 1_800_000_000.75)
        static let due = Date(timeIntervalSince1970: 1_800_086_400)
        static let enabled: ExtensionPreferences = {
            var value = ExtensionPreferences()
            value.set(.omniFocus, enabled: true)
            return value
        }()

        // Feed the same wire format to both the initial import and verification.
        // Two projects share their title. Only their IDs distinguish them.
        static func snapshot(renamed: Bool = false, added: Bool = false) throws -> Data {
            typealias Row = [String: Any]
            let path: Row = ["id": project, "path": ["交付"]]
            let otherTag: Row = ["id": unused, "path": ["已交付"]]
            let assigned: [Row] = [["id": tag, "path": ["跟进"]], ["id": check, "path": ["复核"]]]
            let tags = assigned + [otherTag]
            let projects: [Row] = [project, other].map { ["id": $0, "name": "交付", "folderID": NSNull()] }
            func task(_ id: String, parent: String? = nil, status: TaskLinkStatus = .open) -> Row {
                var row: Row = ["id": id, "title": id, "project": path, "tags": [], "status": status.rawValue,
                                "planned": NSNull(), "due": NSNull(), "completed": NSNull(), "parentID": NSNull(),
                                "displayOnly": id == protected]
                if let parent { row["parentID"] = parent }
                if status == .completed { row["completed"] = planned.timeIntervalSince1970 * 1_000 }
                if id == inbox { row["project"] = NSNull() }
                if id == leaf {
                    row["planned"] = planned.timeIntervalSince1970 * 1_000
                    row["due"] = due.timeIntervalSince1970 * 1_000
                    row["tags"] = assigned
                    if renamed { row["title"] = edited }
                }
                if id == created { row["tags"] = [otherTag] }
                return row
            }
            var rows = [task(root), task(branch, parent: root), task(leaf, parent: branch),
                        task(done, status: .completed), task(dropped, status: .dropped), task(protected), task(inbox)]
            if added { rows.append(task(created, parent: leaf)) }
            let response: Row = ["folderCount": 0, "folders": [], "projectCount": projects.count, "projects": projects,
                                 "tagCount": tags.count, "tags": tags, "count": rows.count, "items": rows]
            return try JSONSerialization.data(withJSONObject: response)
        }
    }

    // Both transports run off the main actor. Record calls at their boundaries
    // so a second mutation cannot pass as a harmless retry after an error.
    private struct Remote: Sendable {
        let sync: OmniRefreshController
        @MainActor init() {
            sync = OmniRefreshController { _ in throw Problem("Unexpected refresh") }
            sync.configure(Sample.enabled, foreground: true, blocked: true)
        }

        enum Event: Equatable { case write, read }
        private let history = OSAllocatedUnfairLock(initialState: [Event]())
        var calls: [Event] { history.withLock { $0 } }

        func writer(id: String = Sample.leaf, reply: Data? = nil) -> OmniTaskWriter {
            OmniTaskWriter { _ in
                history.withLock { $0.append(.write) }
                if let reply { return reply }
                return try JSONEncoder().encode(["id": id])
            }
        }

        func reader(_ data: Data = Data()) -> OmniPlanReader {
            OmniPlanReader {
                history.withLock { $0.append(.read) }
                return data
            }
        }
    }

    private func isolated(_ body: (PlanStore, OmniWriteback, Remote) async throws -> Void) async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        let store = PlanStore(home: home)
        let original = try await OmniPlanReader { try Sample.snapshot() }.readSnapshot()
        try store.mergeSnapshot(original, links: [])
        let service = OmniWriteback()
        try await body(store, service, Remote())
        #expect(!service.busy)
    }

    private func item(_ id: String, in store: PlanStore) throws -> PlanItem {
        try #require(store.items.first { $0.remoteID == id })
    }

    private func draft(_ target: OmniEditTarget, in store: PlanStore) throws -> OmniEditDraft {
        try OmniEditDraft(target: target, catalog: store.catalog, items: store.items, version: store.generation)
    }

    private func rename(in store: PlanStore) throws -> OmniEditDraft {
        var edit = try draft(.edit(item(Sample.leaf, in: store)), in: store)
        edit.values.title = Sample.edited
        return edit
    }

    @Test func choicesExcludeSelfDescendantsOtherProjectsAndClosedTasks() async throws {
        try await isolated { store, _, _ in
            let root = try item(Sample.root, in: store)
            var group = try draft(.edit(root), in: store)
            #expect(group.hasChildren)
            let options = try group.parentOptions(query: "").compactMap(\.remoteID)
            #expect(Set(options).isDisjoint(with: [Sample.root, Sample.branch, Sample.leaf, Sample.inbox,
                                                  Sample.done, Sample.dropped, Sample.protected]))
            group.values.parentID = Sample.leaf
            #expect(throws: Problem.self) { try group.change() }
            group.values.parentID = nil
            group.values.completed = true
            #expect(throws: Problem.self) { try group.change() }

            var edit = try rename(in: store)
            #expect(try edit.parentOptions(query: Sample.branch).compactMap(\.remoteID) == [Sample.branch])
            for invalid in [Sample.leaf, Sample.inbox, Sample.done, Sample.dropped, Sample.protected] {
                edit.values.parentID = invalid
                #expect(throws: Problem.self) { try edit.change() }
            }
            edit.values.parentID = Sample.branch
            edit.selectProject(Sample.other)
            #expect(edit.values.parentID == nil)
            #expect(try edit.parentOptions(query: "").isEmpty)
            #expect(try edit.change().after.projectID == Sample.other)
            edit.values.tagIDs = [Sample.root]
            #expect(throws: Problem.self) { try edit.change() }
        }
    }

    @Test func completedLeafCanReopenButProtectedDroppedAndLegacyDataCannotBeOverwritten() async throws {
        try await isolated { store, _, _ in
            let finished = try item(Sample.done, in: store)
            #expect(throws: Problem.self) { try draft(.child(finished), in: store) }
            var edit = try draft(.edit(finished), in: store)
            #expect(edit.values.completed)
            edit.values.completed = false
            #expect(try !edit.change().after.completed)
            for id in [Sample.protected, Sample.dropped] {
                let target = try item(id, in: store)
                #expect(throws: Problem.self) { try draft(.edit(target), in: store) }
                #expect(throws: Problem.self) { try draft(.child(target), in: store) }
            }
            var legacy = try #require(store.catalog)
            legacy.tags = nil
            legacy.plannedDates = nil
            legacy.displayOnly = nil
            #expect(throws: Problem.self) {
                try OmniEditDraft(target: .edit(finished), catalog: legacy, items: store.items, version: store.generation)
            }
        }
    }

    @Test func comparisonIgnoresTagOrderAndSubsecondsWithinTheSameSecondOnly() async throws {
        try await isolated { store, _, _ in
            var edit = try draft(.edit(item(Sample.leaf, in: store)), in: store)
            edit.values.tagIDs.reverse()
            edit.values.planned = Sample.planned.addingTimeInterval(-0.5)
            #expect(!edit.changed)
            #expect(throws: Problem.self) { try edit.change() }
            edit.values.planned = Sample.planned.addingTimeInterval(0.5)
            #expect(edit.changed)
        }
    }

    @Test func renameUsesOriginalInstantAndPreservesPrivateScheduleAndNotesAfterReadback() async throws {
        try await isolated { store, service, remote in
            let original = try item(Sample.leaf, in: store)
            var local = original
            let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: Sample.planned))
            local.planned = PlanPolicy.calendar.startOfDay(for: next)
            local.note = Sample.note
            try store.save(local, replacing: original, reason: Sample.note)
            let edit = try rename(in: store)
            let change = try edit.change()
            #expect(edit.localDayDiffers)
            #expect(change.before?.planned == Sample.planned && change.after.planned == Sample.planned)
            #expect(change.after.due == Sample.due && change.note == nil)
            let result = try await service.apply(edit, store: store, sync: remote.sync, preferences: { Sample.enabled },
                                                 writer: remote.writer(), reader: remote.reader(Sample.snapshot(renamed: true)),
                                                 links: { [] })
            guard case .saved(let saved) = result else { throw Problem("未能核实新标题") }
            await store.syncActivity.waitForComparison()
            let batch = try #require(store.syncActivity.state.lastChanges)
            #expect(batch.source == .verification && batch.changes.rows.map(\.itemID) == [original.id])
            #expect(batch.changes.rows.first?.fields == [.title])
            #expect(saved.id == original.id && saved.title == Sample.edited)
            #expect(saved.planned == local.planned && saved.remotePlan == original.remotePlan)
            #expect(saved.note == Sample.note && saved.moves.count == 1)
            #expect(remote.calls == [.write, .read])
        }
    }

    @Test func inheritedPlanPreviewTracksParentSelectionAndIgnoresPrivateRescheduling() async throws {
        try await isolated { store, _, _ in
            let parent = try item(Sample.leaf, in: store)
            var local = parent
            local.planned = PlanPolicy.calendar.startOfDay(for: Sample.due)
            try store.save(local, replacing: parent, reason: Sample.note)

            var create = try draft(.create(project: Sample.project), in: store)
            create.values.title = Sample.created
            create.values.parentID = Sample.branch
            #expect(create.inheritedSchedule == nil)
            create.values.parentID = Sample.leaf
            #expect(create.inheritedSchedule?.time == Sample.planned)
            #expect(create.inheritedSchedule?.inherited == true)
            #expect(try create.change().after.planned == nil)

            create.values.planned = Sample.due
            #expect(create.inheritedSchedule == nil)
            #expect(try create.change().after.planned == Sample.due)
            create.values.planned = nil
            #expect(create.inheritedSchedule?.time == Sample.planned)
            create.selectProject(Sample.other)
            #expect(create.inheritedSchedule == nil)
        }
    }

    @Test func restrictedCreateChecksTheDestinationBeforeWritingAndVerifiesTheReceipt() async throws {
        try await isolated { store, service, remote in
            let target = OmniEditTarget.scheduled(project: nil, tag: Sample.unused, planned: nil, folderID: nil,
                                                  requireProject: false, projectIDs: [Sample.project])
            var form = try draft(target, in: store)
            form.values.title = Sample.created
            #expect(form.needsProjectSelection)
            #expect(try form.parentOptions(query: "").isEmpty)
            for id in [nil, Sample.other] {
                form.selectProject(id)
                await #expect(throws: Problem.self) {
                    try await service.apply(form, store: store, sync: remote.sync, preferences: { Sample.enabled },
                                            writer: remote.writer(), reader: remote.reader(), links: { [] })
                }
            }
            #expect(remote.calls.isEmpty)
            form.selectProject(Sample.project)
            form.values.parentID = Sample.leaf
            #expect(form.inheritedSchedule?.time == Sample.planned)
            #expect(try form.change().after.planned == nil)
            let result = try await service.apply(form, store: store, sync: remote.sync, preferences: { Sample.enabled },
                                                 writer: remote.writer(id: Sample.created),
                                                 reader: remote.reader(Sample.snapshot(added: true)), links: { [] })
            guard case .saved(let child) = result else { throw Problem("未能核实限定项目的新任务") }
            #expect(child.project?.id == Sample.project && child.tags.map(\.id) == [Sample.unused])
            #expect(remote.calls == [.write, .read])
        }
    }

    @Test func newChildUsesParentProjectAndRequiresMatchingReceiptAndTags() async throws {
        try await isolated { store, service, remote in
            let parent = try item(Sample.leaf, in: store)
            var edit = try draft(.child(parent), in: store)
            edit.values.title = Sample.created
            edit.values.tagIDs = [Sample.unused]
            let change = try edit.change()
            #expect(change.id == nil && change.before == nil)
            #expect(change.after.projectID == Sample.project && change.after.parentID == Sample.leaf)
            #expect(edit.inheritedSchedule?.time == Sample.planned && change.after.planned == nil)
            let result = try await service.apply(edit, store: store, sync: remote.sync, preferences: { Sample.enabled },
                                                 writer: remote.writer(id: Sample.created),
                                                 reader: remote.reader(Sample.snapshot(added: true)), links: { [] })
            guard case .saved(let child) = result else { throw Problem("未能核实新子任务") }
            #expect(child.remoteID == Sample.created && child.tags.map(\.id) == [Sample.unused])
            #expect(store.catalog?.parents[Sample.created] == Sample.leaf)
            var rename = try draft(.edit(child), in: store)
            #expect(!rename.changed && rename.inheritedSchedule?.time == Sample.planned)
            rename.values.title = Sample.edited
            let renamed = try rename.change()
            #expect(renamed.before?.planned == nil && renamed.after.planned == nil)
            #expect(remote.calls == [.write, .read])
        }
    }

    @Test func duplicateCreateReceiptCannotConfirmAnExistingLookalike() async throws {
        try await isolated { store, service, remote in
            var create = try draft(.create(project: Sample.project), in: store)
            create.values.title = Sample.root
            let outcome = try await service.apply(create, store: store, sync: remote.sync, preferences: { Sample.enabled },
                                                  writer: remote.writer(id: Sample.root),
                                                  reader: remote.reader(Sample.snapshot()), links: { [] })
            guard case .needsRefresh = outcome else { throw Problem("误把旧任务当作新建回执") }
            #expect(remote.calls == [.write])
            #expect(!service.busy)
        }
    }

    @Test func disabledOrStaleDraftNeverReachesTransport() async throws {
        try await isolated { store, service, remote in
            let edit = try rename(in: store)
            for preferences in [ExtensionPreferences(), Sample.enabled] {
                if preferences == Sample.enabled { try store.save(PlanItem(title: Sample.note), replacing: nil) }
                await #expect(throws: Problem.self) {
                    try await service.apply(edit, store: store, sync: remote.sync, preferences: { preferences },
                                            writer: remote.writer(), reader: remote.reader(), links: { [] })
                }
            }
            #expect(remote.calls.isEmpty)
        }
    }

    @Test func readbackFailureOrConflictingSnapshotNeverRetriesOrClaimsSuccess() async throws {
        for data in [Data(), try Sample.snapshot()] {
            try await isolated { store, service, remote in
                let edit = try rename(in: store)
                let result = try await service.apply(edit, store: store, sync: remote.sync, preferences: { Sample.enabled },
                                                     writer: remote.writer(), reader: remote.reader(data), links: { [] })
                guard case .needsRefresh(let reason) = result else { throw Problem("错误确认了写入") }
                #expect(reason == OmniWritePolicy.reconcile)
                #expect(remote.sync.requiresRefresh && remote.sync.paused)
                await #expect(throws: Problem.self) {
                    try await service.apply(try rename(in: store), store: store, sync: remote.sync,
                                            preferences: { Sample.enabled }, writer: remote.writer(),
                                            reader: remote.reader(), links: { [] })
                }
                #expect(remote.calls == [.write, .read])
                #expect(try item(Sample.leaf, in: store).title == Sample.leaf)
            }
        }
    }

    @Test func definiteRejectionReturnsEditableErrorWithoutReadback() async throws {
        try await isolated { store, service, remote in
            let edit = try rename(in: store)
            let stale = Data(#"{"failure":"stale"}"#.utf8)
            await #expect(throws: TaskNotCreated.self) {
                try await service.apply(edit, store: store, sync: remote.sync, preferences: { Sample.enabled },
                                        writer: remote.writer(reply: stale), reader: remote.reader(), links: { [] })
            }
            #expect(remote.calls == [.write])
            #expect(store.generation == edit.version)
            #expect(!remote.sync.requiresRefresh)
        }
    }

    @Test("新建回执不明时重开表单、切换扩展、刷新失败均不能再次提交，成功刷新后解除")
    func lostCreateReceiptKeepsAllWritesLockedUntilRefresh() async throws {
        try await isolated { store, service, remote in
            var attempts = Int.zero
            let sync = OmniRefreshController { trigger in
                attempts += 1
                let data = attempts == 1 ? Data() : try Sample.snapshot(added: true)
                return try await OmniPlanSync.run(trigger, store: store, preferences: { Sample.enabled },
                                                  reader: remote.reader(data), links: { [] })
            }
            defer { sync.stop() }
            sync.configure(Sample.enabled, foreground: true, blocked: true)
            @MainActor func newDraft() throws -> OmniEditDraft {
                var form = try draft(.child(item(Sample.leaf, in: store)), in: store)
                form.values.title = Sample.created
                form.values.tagIDs = [Sample.unused]
                return form
            }
            @MainActor func submit(_ form: OmniEditDraft) async throws -> OmniWriteback.Outcome {
                try await service.apply(form, store: store, sync: sync, preferences: { Sample.enabled },
                                        writer: remote.writer(reply: Data()), reader: remote.reader(), links: { [] })
            }
            guard case .needsRefresh = try await submit(newDraft()) else { throw Problem("未识别丢失的回执") }
            #expect(sync.requiresRefresh && sync.paused && !service.busy)
            sync.plannerClosed()
            sync.configure(ExtensionPreferences(), foreground: false, blocked: false)
            sync.configure(Sample.enabled, foreground: true, blocked: false)
            for attempt in 1...2 {
                #expect(sync.requiresRefresh)
                sync.configure(Sample.enabled, foreground: true, blocked: true)
                await #expect(throws: Problem.self) { try await submit(newDraft()) }
                await #expect(throws: Problem.self) { try await submit(rename(in: store)) }
                sync.configure(Sample.enabled, foreground: true, blocked: false)
                #expect(throws: Problem.self) { try sync.beginWrite(.completion) }
                sync.startManual()
                let deadline = ContinuousClock.now + .seconds(5)
                while sync.reading != nil {
                    guard ContinuousClock.now < deadline else { throw Problem("刷新超时") }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(attempts == attempt)
            }
            #expect(!sync.requiresRefresh && !sync.paused)
            #expect(try item(Sample.created, in: store).title == Sample.created)
            #expect(remote.calls == [.write, .read, .read])
            let saved = try await service.apply(rename(in: store), store: store, sync: sync,
                                                preferences: { Sample.enabled }, writer: remote.writer(),
                                                reader: remote.reader(Sample.snapshot(renamed: true, added: true)),
                                                links: { [] })
            guard case .saved = saved else { throw Problem("核对后未恢复写入") }
            #expect(remote.calls == [.write, .read, .read, .write, .read])
        }
    }

    @Test func lostReceiptAndRevokedAccessStopBeforeReadback() async throws {
        for lost in [true, false] {
            try await isolated { store, service, remote in
                let edit = try rename(in: store)
                var access = Sample.enabled
                let result = try await service.apply(edit, store: store, sync: remote.sync, preferences: {
                    defer { access = ExtensionPreferences() }
                    return access
                }, writer: remote.writer(reply: lost ? Data() : nil), reader: remote.reader(), links: { [] })
                guard case .needsRefresh(let message) = result else { throw Problem("未核对就确认了写入") }
                #expect(message == (lost ? OmniWritePolicy.verify : OmniWritePolicy.reconcile))
                #expect(store.generation == edit.version)
                #expect(remote.calls == [.write])
            }
        }
    }
}

extension OmniWritebackTests {
    @Test("普通新建不能消费尚未同步的既有回执")
    func duplicateReceiptOutsideCatalogNeedsVerification() async throws {
        try await isolated { store, service, remote in
            let linkID = UUID(), key = EntryKey(library: UUID(), document: UUID())
            try store.taskLinks.reserve(id: linkID, key: key, anchor: nil, title: Sample.edited)
            try store.taskLinks.bind(id: linkID, remoteID: Sample.created)
            let unchanged = store.taskLinks.reviewRevisionCheck()
            var form = try draft(.create(project: Sample.project), in: store)
            form.values.title = Sample.created
            let result = try await service.apply(form, store: store, sync: remote.sync, preferences: { Sample.enabled },
                writer: remote.writer(id: Sample.created), reader: remote.reader(Sample.snapshot(added: true)),
                links: { store.taskLinks.items })
            guard case .needsRefresh = result else { throw PlanArchivePolicy.invalidSync }
            #expect(remote.sync.requiresRefresh && remote.calls == [.write])
            #expect(!store.items.contains { $0.remoteID == Sample.created })
            try unchanged()
        }
    }

    @Test("出队前出现新占位则撤回新建，不改动现有预留")
    func queuedCreationPinsTheCountedOutbox() async throws {
        try await isolated { store, service, remote in
            let home = store.reportHome, key = EntryKey(library: UUID(), document: UUID())
            var form = try draft(.create(project: Sample.project), in: store)
            form.values.title = Sample.created
            let pending = UUID()
            await #expect(throws: TaskNotCreated.self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    try DispatchQueue.main.sync {
                        try MainActor.assumeIsolated {
                            try TaskLinkStore(home: home).reserve(id: pending, key: key, anchor: nil, title: Sample.edited)
                        }
                    }
                }) {
                    try await service.apply(form, store: store, sync: remote.sync, preferences: { Sample.enabled },
                        writer: remote.writer(id: Sample.created), reader: remote.reader(), links: { [] })
                }
            }
            #expect(!remote.sync.requiresRefresh && remote.calls.isEmpty)
            #expect(TaskLinkStore(home: home).items.map(\.id) == [pending])
        }
    }
}
