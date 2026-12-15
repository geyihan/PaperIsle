import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作周报打开、切换范围与输出")
@MainActor
struct WorkWeekInputTests {
    private enum Sample {
        static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        static let cross = "上周安排本周交付", current = "如期交付", ahead = "提前交付", inbox = "无排期交付"
        static let note = "只保留在本机的任务备注"
        static let summary = "已交接校对工作"
        static let client = OmniCatalog.Folder(id: "hub", name: "阅读中心", parentID: nil)
        static let branch = OmniCatalog.Folder(id: "shop", name: "书店", parentID: client.id)
        static let other = OmniCatalog.Folder(id: "hall", name: "活动室", parentID: client.id)
        static let project = OmniCatalog.Project(id: "event", name: "演讲", folderID: branch.id)
        static let path = PlanFacet(id: project.id, path: [client.name, branch.name, project.name])
        static let record = "delivery"
        static let observationTimeout = Duration.seconds(5)
    }

    private typealias S = Sample

    private func fixture(_ body: (PlanStore, URL, Date) throws -> Void) throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let store = PlanStore(home: root)
        #expect(throws: Problem.self) { try WorkWeekInput(store: store, filter: .init(), now: S.now) }
        let monday = try WorkWeekInput.monday(containing: S.now, through: S.now)
        let before = monday.addingTimeInterval(-1)
        func task(_ id: String, _ title: String, planned: Date?, completed: Date) -> OmniPlanRecord {
            OmniPlanRecord(id: id, title: title, project: nil, tags: [], planned: planned,
                           due: nil, completed: completed, status: .completed)
        }
        let tasks = [
            task("cross", S.cross, planned: before, completed: monday),
            task("current", S.current, planned: monday, completed: S.now),
            task("ahead", S.ahead, planned: monday, completed: before),
            task("inbox", S.inbox, planned: nil, completed: S.now)
        ]
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: tasks.map(\.id), parents: [:])
        try store.mergeSnapshot(.init(items: tasks, catalog: catalog), links: [], at: S.now)
        try body(store, root, monday)
    }

    @Test("实际交付三项，计划内两项全部完成，切回上周后只显示提前完成项")
    func actualAndScheduled() throws {
        try fixture { store, _, monday in
            let input = try WorkWeekInput(store: store, filter: .init(), now: S.now)
            #expect(input.start == monday && input.synced == S.now)
            let page = try WorkWeekPage(input: input, start: monday, filter: input.filter)
            let draft = WorkWeekDraft(start: monday, summary: S.summary)
            let report = try page.report(for: draft, filter: input.filter)
            let markdown = try report.make(draft)
            let material = try report.writingMaterial(draft)
            for text in [markdown.markdown, material] {
                #expect(text.contains("实际完成 3 项") && text.contains("2/2") && text.contains("100%"))
                #expect(text.contains(S.cross) && text.contains(S.inbox) && text.contains(S.current))
                #expect(text.contains(S.summary) && !text.contains(S.ahead))
            }
            #expect(try markdown.draft().body == markdown.body)
            try input.verifyOutput(store: store, page: page, draft: draft, filter: input.filter)
            let prior = try #require(WeekPolicy.shift(monday, by: WeekPolicy.prior))
            let previous = try input.load(start: prior, filter: input.filter)
            #expect(previous.completed.map(\.title) == [S.ahead])
            #expect(store.generation == input.version)
        }
    }

    @Test("拒绝错误时间、失效筛选和无客户的混合来源")
    func rejectsInvalidInput() throws {
        try fixture { store, _, monday in
            let input = try WorkWeekInput(store: store, filter: .init(), now: S.now)
            let next = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
            #expect(throws: Problem.self) { try WorkWeekInput.monday(containing: next, through: S.now) }
            #expect(throws: Problem.self) { try WorkWeekInput.monday(containing: .distantPast, through: S.now) }
            #expect(throws: Problem.self) { try input.load(start: next, filter: .init()) }
            #expect(throws: Problem.self) { try input.load(start: monday.addingTimeInterval(1), filter: .init()) }
            let tooLong = String(repeating: "书", count: PlannerLayout.filterLimit + 1)
            let bad: [OmniTodayIndex.Filter] = [
                .init(query: tooLong), .init(folderID: ""), .init(project: .project("")),
                .init(tag: .tag("")), .init(project: .inbox, folderID: "club"), .init(sources: .all)
            ]
            for filter in bad {
                #expect(throws: Problem.self) { try WorkWeekInput(store: store, filter: filter, now: S.now) }
            }
            #expect(throws: Problem.self) { try input.load(start: monday, filter: .init(folderID: "missing")) }
        }
    }

    @Test("筛选、周次、打开时刻不同或归档在外部被写入时，失效预览无法输出")
    func rejectsStaleOutput() throws {
        try fixture { store, root, monday in
            let input = try WorkWeekInput(store: store, filter: .init(), now: S.now)
            let scoped = OmniTodayIndex.Filter(query: S.current)
            let page = try WorkWeekPage(input: input, start: monday, filter: scoped)
            #expect(page.week.completed.map(\.title) == [S.current])
            let draft = WorkWeekDraft(start: monday)
            let prior = try #require(WeekPolicy.shift(monday, by: WeekPolicy.prior))
            #expect(throws: Problem.self) { try page.report(for: WorkWeekDraft(start: prior), filter: scoped) }
            #expect(throws: Problem.self) { try page.report(for: draft, filter: input.filter) }
            #expect(throws: Problem.self) {
                try input.verifyOutput(store: store, page: page, draft: draft, filter: input.filter)
            }
            let later = try WorkWeekInput(store: store, filter: scoped, now: S.now.addingTimeInterval(1))
            #expect(throws: Problem.self) {
                try later.verifyOutput(store: store, page: page, draft: draft, filter: scoped)
            }
            try input.verifyOutput(store: store, page: page, draft: draft, filter: scoped)
            let external = PlanStore(home: root)
            let original = try #require(external.items.first)
            var updated = original
            updated.note = S.note
            try external.save(updated, replacing: original)
            #expect(store.generation == input.version)
            #expect(throws: Problem.self) {
                try input.verifyOutput(store: store, page: page, draft: draft, filter: scoped)
            }
        }
    }

    @Test("相同数量的不同客户集合不能共用预览，已排除的客户、过期成果、外部改写均会阻止输出")
    func mergedRevision() throws {
        try fixture { store, root, monday in
            let record = OmniPlanRecord(id: S.record, title: S.current, project: S.path, tags: [],
                                        planned: monday, due: nil, completed: S.now, status: .completed)
            let catalog = OmniCatalog(folders: [S.client, S.branch, S.other], projects: [S.project],
                                      taskIDs: [record.id], parents: [:])
            try store.mergeSnapshot(.init(items: [record], catalog: catalog), links: [], at: S.now)
            let input = try WorkWeekInput(store: store, filter: .init(), now: S.now)
            let filter = OmniTodayIndex.Filter(sources: .all)
            let folders: Set<String> = [S.client.id, S.branch.id]
            let page = try WorkWeekPage(input: input, start: monday, filter: filter, reportFolders: folders)
            let selected = try #require(page.week.completed.first)
            #expect(page.customers == 1 && page.week.customer(for: selected)?.id == S.branch.id)
            let draft = WorkWeekDraft(start: monday, reportFolders: folders, highlights: [selected.id])
            try input.verifyOutput(store: store, page: page, draft: draft, filter: filter)
            var changed = draft
            changed.reportFolders = [S.client.id, S.other.id]
            #expect(!page.matches(start: monday, filter: filter, reportFolders: changed.reportFolders))
            #expect(throws: Problem.self) { try page.report(for: changed, filter: filter) }
            #expect(throws: Problem.self) {
                try input.verifyOutput(store: store, page: page, draft: changed, filter: filter)
            }
            changed = draft
            changed.highlights = [UUID()]
            #expect(throws: Problem.self) {
                try input.verifyOutput(store: store, page: page, draft: changed, filter: filter)
            }
            #expect(store.generation == input.version)
            let external = PlanStore(home: root)
            var preferences = external.preferences
            preferences.workScope = .init(excludedFolders: [S.branch.id])
            try external.configure(preferences)
            #expect(throws: Problem.self) {
                try input.verifyOutput(store: store, page: page, draft: draft, filter: filter)
            }
            let reloaded = try WorkWeekInput(store: external, filter: .init(), now: S.now)
            #expect(throws: Problem.self) {
                try reloaded.load(start: monday, filter: filter, reportFolders: folders)
            }
        }
    }

    @Test("精选全部取消仍是未保存的选择，另存后相同选择不再提示，恢复默认即可退出")
    func confirmation() throws {
        var draft = WorkWeekDraft(start: try WorkWeekInput.monday(containing: S.now, through: S.now))
        #expect(!draft.needsConfirmation(saved: nil))
        draft.highlights = []
        #expect(draft.needsConfirmation(saved: nil))
        let saved = draft.edits
        #expect(!draft.needsConfirmation(saved: saved))
        draft.highlights = [UUID()]
        #expect(draft.needsConfirmation(saved: saved))
        draft.highlights = nil
        #expect(!draft.needsConfirmation(saved: saved))
        draft.summary = S.summary
        #expect(draft.needsConfirmation(saved: saved))
        #expect(!draft.needsConfirmation(saved: draft.edits))
    }

    @Test("外部替换计划文件会通知周报，停止观察不重载计划或修改任务")
    func externalChanges() async throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let store = PlanStore(home: root)
        try store.save(PlanItem(title: S.current), replacing: nil)
        let version = store.generation
        let cancelled = Task { try await store.monitorReportRevision(version) }
        await Task.yield()
        cancelled.cancel()
        try await cancelled.value
        try store.checkRevision(version)
        let running = Task { try await store.monitorReportRevision(version) }
        let deadline = Task {
            try await Task.sleep(for: S.observationTimeout)
            running.cancel()
        }
        defer { running.cancel(); deadline.cancel() }
        await Task.yield()
        let external = PlanStore(home: root)
        try external.save(PlanItem(title: S.cross), replacing: nil)
        await #expect(throws: Problem.self) { try await running.value }
        #expect(store.generation == version && store.items.map(\.title) == [S.current])
        #expect(PlanStore(home: root).items.count == external.items.count)
    }
}
