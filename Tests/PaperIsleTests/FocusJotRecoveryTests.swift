import Foundation
import Testing
@testable import PaperIsle

@MainActor
@Suite("计划中心找回专注随手记")
struct FocusJotRecoveryTests {
    private enum Sample {
        static let source = "cycle", copy = "cycle.0", title = "每日核对"
        static let first = "2026-12-07"
        static let original = "  旧任务草稿\r\n\t原样保留 "
        static let active = "新一期", past = "历史副本", edited = "后来编辑"
        static let malformed = Data("invalid".utf8)
        static let unrelated = "unrelated", folder = "nested"
        static let minutes = 17, single = 1
    }

    private func isolated(_ body: (URL) async throws -> Void) async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        try await body(home)
    }

    private func series(advanced: Bool) throws -> OmniSnapshot {
        let first = try WeekPolicy.decode(Sample.first)
        let next = try #require(WeekPolicy.shift(first, by: WeekPolicy.next))
        let ids = advanced ? [Sample.source, Sample.copy] : [Sample.source]
        let records = ids.map { id in
            OmniPlanRecord(id: id, title: Sample.title, project: nil, tags: [],
                           planned: id == Sample.source && advanced ? next : first, due: nil,
                           completed: id == Sample.copy ? first : nil, status: id == Sample.copy ? .completed : .open)
        }
        let states = ids.map { ($0, OmniCatalog.CompletionState(repeating: true, past: $0 == Sample.copy, modified: nil)) }
        let days = advanced ? [Sample.source: next, Sample.copy: first] : [Sample.source: first]
        return OmniSnapshot(items: records, catalog: OmniCatalog(
            folders: [], projects: [], taskIDs: ids, parents: [:], tags: [],
            plannedDates: days, displayOnly: [], completionStates: Dictionary(uniqueKeysWithValues: states)))
    }

    private func store(_ item: PlanItem, home: URL) -> FocusJotStore {
        FocusJotStore(home: home, taskID: item.id, reviewIdentity: item.reviewIdentity)
    }

    private func path(_ store: FocusJotStore) -> URL {
        store.home.appending(path: store.recordID.uuidString + FocusJotPolicy.file)
    }

    @Test("完成或取消后重启可取回草稿，活动会话即使没有打开编辑器也仍受保护",
          arguments: [PlanStatus.done, .cancelled])
    func closedTask(_ status: PlanStatus) async throws {
        try await isolated { home in
            let initial = Workspace(files: .init(home: home))
            var seed = PlanItem(title: Sample.title)
            seed.actualMinutes = Sample.minutes
            try initial.plans.save(seed, replacing: nil)
            let task = try #require(initial.plans.items.first)
            initial.startFocusSession(task, returnFilter: .init(scope: .day))
            let session = try #require(initial.focusSession)
            let draft = store(task, home: home)
            _ = try draft.save(Sample.original, replacing: nil)
            try initial.plans.save(PlanWorkflow.updating(task, status: status), replacing: task)
            #expect(session.jot == nil)
            let active = try await FocusJotRecovery.list(in: initial)
            #expect(active.rows.isEmpty)
            initial.endFocusSession(reopenPlanner: false)

            let model = Workspace(files: initial.files)
            let closed = try #require(model.plans.items.first)
            #expect(closed.status == status && closed.actualMinutes == Sample.minutes)
            let page = try await FocusJotRecovery.list(in: model)
            let row = try #require(page.rows.first)
            #expect(row.store == draft)
            model.installFocus(FocusSessionState(resuming: session.checkpoint()))
            #expect(throws: (any Error).self) { try page.read(row, in: model) }
            #expect(throws: (any Error).self) { try page.discard(row, in: model) }
            model.endFocusSession(reopenPlanner: false)

            let refreshed = try await FocusJotRecovery.list(in: model)
            let current = try #require(refreshed.rows.first)
            var copied = String()
            try refreshed.copy(current, in: model) { copied = $0; return true }
            #expect(copied.utf8.elementsEqual(Sample.original.utf8))
            try refreshed.discard(current, in: model)
            #expect(try draft.load() == nil)
            #expect(model.plans.generation == refreshed.version && model.plans.items == [closed])
            #expect(PlanStore(home: home).items == [closed])
        }
    }

    @Test("普通远端任务完成后能复制原稿，重开任务则旧舍弃确认失效")
    func completedRemote() async throws {
        try await isolated { home in
            let model = Workspace(files: .init(home: home))
            let open = OmniPlanRecord(id: Sample.source, title: Sample.title, project: nil, tags: [],
                                      planned: nil, due: nil, completed: nil, status: .open)
            let done = OmniPlanRecord(id: Sample.source, title: Sample.title, project: nil, tags: [],
                                      planned: nil, due: nil, completed: .now, status: .completed)
            try model.plans.merge([open], links: [])
            let owner = try #require(model.plans.items.first)
            let draft = store(owner, home: home)
            let saved = try draft.save(Sample.original, replacing: nil)
            try model.plans.merge([done], links: [])
            let restored = Workspace(files: model.files)
            let index = try await FocusJotRecovery.list(in: restored)
            let row = try #require(index.rows.first)
            #expect(row.store == draft)
            #expect(try index.read(row, in: restored) == Sample.original)
            try restored.plans.merge([open], links: [])
            #expect(throws: (any Error).self) { try index.discard(row, in: restored) }
            let updated = try await FocusJotRecovery.list(in: restored)
            #expect(updated.rows.isEmpty)
            #expect(try draft.load() == saved)
        }
    }

    @Test("已舍弃的记录不占找回名额，可编辑空白稿仍计入上限")
    func discardedRecordsDoNotCount() async throws {
        try await isolated { home in
            let model = Workspace(files: .init(home: home))
            let old = store(PlanItem(title: Sample.title), home: home)
            let removed = try old.save(Sample.original, replacing: nil)
            try old.discard(removed)
            let draft = store(PlanItem(title: Sample.title), home: home)
            let saved = try draft.save(Sample.active, replacing: nil)
            let page = try await FocusJotRecovery.list(in: model, maxCandidates: Sample.single)
            #expect(page.rows.map(\.id) == [draft.recordID])
            _ = try old.save(String(), replacing: nil)
            await #expect(throws: (any Error).self) {
                try await FocusJotRecovery.list(in: model, maxCandidates: Sample.single)
            }
            #expect(try draft.load() == saved)
            #expect(try old.load()?.text == String())
        }
    }

    @Test("跨期并重启后只找回原始双键，复制和舍弃均不改下一期或历史副本")
    func afterRollover() async throws {
        try await isolated { home in
            let files = WorkspaceFiles(home: home)
            let initial = Workspace(files: files)
            try initial.plans.mergeSnapshot(series(advanced: false), links: [])
            let task = try #require(initial.plans.items.first)
            let original = store(task, home: home)
            _ = try original.save(Sample.original, replacing: nil)
            let before = try await FocusJotRecovery.list(in: initial)
            #expect(before.rows.isEmpty && before.unreadable == .zero)
            try initial.plans.mergeSnapshot(series(advanced: true), links: [])
            let reopened = Workspace(files: files)
            let active = try #require(reopened.plans.items.first { $0.remoteID == Sample.source })
            let past = try #require(reopened.plans.items.first { $0.remoteID == Sample.copy })
            #expect(active.id == task.id && active.reviewIdentity != task.reviewIdentity)
            #expect(past.id != task.id && past.reviewIdentity == task.reviewIdentity)
            let next = store(active, home: home), historical = store(past, home: home)
            #expect(try next.load() == nil)
            #expect(try historical.load() == nil)
            let nextSnapshot = try next.save(Sample.active, replacing: nil)
            let pastSnapshot = try historical.save(Sample.past, replacing: nil)
            let generation = reopened.plans.generation
            let index = try await FocusJotRecovery.list(in: reopened)
            #expect(index.rows.map(\.id) == [original.recordID])
            let row = try #require(index.rows.first)
            #expect(row.store == original)
            var copied = String()
            try index.copy(row, in: reopened) { copied = $0; return true }
            #expect(copied.utf8.elementsEqual(Sample.original.utf8))
            #expect(try original.load()?.text == Sample.original)
            try index.discard(row, in: reopened)
            #expect(try original.load() == nil)
            #expect(try next.load() == nextSnapshot)
            #expect(try historical.load() == pastSnapshot)
            #expect(reopened.focusSession == nil && reopened.plans.generation == generation)
            let final = try await FocusJotRecovery.list(in: Workspace(files: files))
            #expect(final.rows.isEmpty && final.unreadable == .zero)
        }
    }

    @Test("错误文件键、损坏内容及符号链接不显示，目录和其他文件不扫描，正常归属不打开")
    func strictFileSelection() async throws {
        try await isolated { home in
            let model = Workspace(files: .init(home: home))
            let item = PlanItem(title: Sample.title)
            try model.plans.save(item, replacing: nil)
            try Sample.malformed.write(to: path(store(item, home: home)))
            let archived = store(PlanItem(title: Sample.title), home: home)
            _ = try archived.save(Sample.original, replacing: nil)
            let files = FileManager.default
            let swapped = path(store(PlanItem(title: Sample.title), home: home))
            let corrupt = path(store(PlanItem(title: Sample.title), home: home))
            let linked = path(store(PlanItem(title: Sample.title), home: home))
            try files.copyItem(at: path(archived), to: swapped)
            try Sample.malformed.write(to: corrupt)
            try files.createSymbolicLink(at: linked, withDestinationURL: path(archived))
            try Sample.malformed.write(to: home.appending(path: Sample.unrelated + FocusJotPolicy.file))
            let nested = home.appending(path: Sample.folder, directoryHint: .isDirectory)
            try files.createDirectory(at: nested, withIntermediateDirectories: false)
            _ = try store(PlanItem(title: Sample.title), home: nested).save(Sample.edited, replacing: nil)
            let index = try await FocusJotRecovery.list(in: model)
            #expect(index.rows.map(\.id) == [archived.recordID])
            #expect(index.unreadable == [swapped, corrupt, linked].count)
            #expect(try Data(contentsOf: corrupt) == Sample.malformed)
        }
    }

    @Test("检查后计划发生变动或稿件改回原文，旧确认也不能复制或舍弃")
    func staleRecovery() async throws {
        try await isolated { home in
            let model = Workspace(files: .init(home: home))
            let owner = PlanItem(title: Sample.title)
            let archived = store(owner, home: home)
            let first = try archived.save(Sample.original, replacing: nil)
            let index = try await FocusJotRecovery.list(in: model)
            let row = try #require(index.rows.first)
            let second = try archived.save(Sample.edited, replacing: first)
            let latest = try archived.save(Sample.original, replacing: second)
            #expect(throws: (any Error).self) { try index.read(row, in: model) }
            #expect(throws: (any Error).self) { try index.discard(row, in: model) }
            let fresh = try await FocusJotRecovery.list(in: model)
            let current = try #require(fresh.rows.first)
            let elsewhere = PlanStore(home: home)
            try elsewhere.save(owner, replacing: nil)
            var wrote = false
            #expect(throws: (any Error).self) {
                try fresh.copy(current, in: model) { _ in wrote = true; return true }
            }
            #expect(!wrote)
            #expect(throws: (any Error).self) { try fresh.discard(current, in: model) }
            #expect(try archived.load() == latest)
            model.plans.reload()
            let reloaded = try await FocusJotRecovery.list(in: model)
            #expect(reloaded.rows.isEmpty)
        }
    }
}
