import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作范围下的项目、今日任务与报告")
struct WorkScopeReportTests {
    private typealias S = Sample
    private enum Sample {
        static let start = "2026-12-14"
        static let root = OmniCatalog.Folder(id: "book", name: "书店", parentID: nil)
        static let child = OmniCatalog.Folder(id: "meet", name: "讲座", parentID: root.id)
        static let nested = OmniCatalog.Folder(id: "trial", name: "排练", parentID: child.id)
        static let visible = OmniCatalog.Project(id: "event", name: "新书", folderID: child.id)
        static let twin = OmniCatalog.Project(id: "duplicate", name: visible.name, folderID: child.id)
        static let inside = OmniCatalog.Project(id: "practice", name: "彩排", folderID: nested.id)
        static let outside = OmniCatalog.Project(id: "desk", name: "前台", folderID: root.id)
        static let visiblePath = PlanFacet(id: visible.id, path: [root.name, child.name, visible.name])
        static let hiddenPath = PlanFacet(id: twin.id, path: visiblePath.path)
        static let trial = PlanFacet(id: inside.id, path: [root.name, child.name, nested.name, inside.name])
        static let other = PlanFacet(id: outside.id, path: [root.name, outside.name])
        static let scope = PlanWorkScope(includedFolders: [child.id], excludedFolders: [nested.id],
                                         excludedProjects: [twin.id])
        static let mixed = OmniTodayIndex.Filter(folderID: root.id, sources: .all)
        static let actual = "发布书单", local = "通知读者", omitted = "演练条目"
        static let doneID = "done", lateID = "late", hiddenID = "omit"
        static let missingFolder = "removed"
        static let rejected = OmniTodayIndex.Filter(project: .project(twin.id))
        static let step: TimeInterval = 1

        static func catalog(_ items: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
            OmniCatalog(folders: [root, child, nested], projects: [visible, twin, inside, outside],
                        taskIDs: items.compactMap(\.remoteID), parents: parents)
        }
    }

    private let start: Date, now: Date, items: [PlanItem], catalog: OmniCatalog

    init() throws {
        let day = try WeekPolicy.decode(S.start)
        let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: day))
        let following = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
        start = day
        now = day.addingTimeInterval(S.step)
        let samples = [
            PlanItem(title: S.actual, origin: .omniFocus, status: .done, planned: day, completed: day,
                     project: S.visiblePath, remoteID: S.doneID),
            PlanItem(title: S.local, status: .done, planned: day, completed: day, project: S.visiblePath),
            PlanItem(title: S.omitted, origin: .omniFocus, status: .done, planned: day, completed: day,
                     project: S.hiddenPath, remoteID: S.hiddenID),
            PlanItem(title: S.omitted, origin: .omniFocus, planned: following, due: day, project: S.trial,
                     remoteID: S.lateID),
            PlanItem(title: S.omitted, origin: .omniFocus, planned: day, project: S.other, remoteID: S.outside.id),
            PlanItem(title: S.omitted, origin: .omniFocus, planned: day, remoteID: S.root.id),
            PlanItem(title: S.omitted, planned: next, project: S.hiddenPath),
            PlanItem(title: S.omitted, origin: .markdown, status: .done, completed: day,
                     key: EntryKey(library: UUID(), document: UUID()), project: S.trial,
                     markdown: .init(line: 1, text: S.omitted, heading: nil))
        ]
        items = samples
        catalog = S.catalog(samples)
    }

    @Test("只保留必要的上级目录，停用被排除的常用筛选，收件箱不越过纳入条件")
    func directory() throws {
        let work = try S.scope.resolve(catalog: catalog)
        let folders = try OmniFolderIndex(catalog: catalog, work: work)
        #expect(folders.folders.map(\.id) == [S.root.id, S.child.id])
        #expect(try folders.projectIDs(in: S.root.id) == [S.visible.id])
        #expect(try folders.resolve(.init(folderID: S.root.id, projectID: S.twin.id)) == nil)
        #expect(try folders.resolve(.init(folderID: S.nested.id)) == nil)
        let today = try OmniTodayIndex(catalog: catalog, items: items, workScope: S.scope)
        let page = try today.page(now: now)
        #expect(page.completed == 1 && page.pending == 0)
        #expect(page.projects.map(\.id) == [S.visible.id])
        #expect(!page.selection.allowsInbox)
        #expect(try today.page(now: now, filter: .init(project: .inbox)).projectUnavailable)
        #expect(try today.page(now: now, filter: S.rejected).projectUnavailable)
        #expect(try today.page(now: now, filter: .init(folderID: S.nested.id)).folderUnavailable)
        #expect(try today.page(now: now, filter: S.mixed).completed == 2)
    }

    @Test("项目进度、目录搜索和关联文档的项目清单使用相同范围，过期选择不扩大")
    func projects() throws {
        let index = try OmniProjectIndex(catalog: catalog, items: items, sources: .all, workScope: S.scope)
        let page = try index.page(selection: .folder(S.root.id), scope: .all, collapsed: [], now: now)
        #expect(page.projectIDs == [S.visible.id])
        #expect(page.progress?.map(\.id) == page.projectIDs)
        #expect(page.total == 2 && page.finished == 2)
        #expect(page.counts[.pending] == 0 && page.counts[.week] == 2)
        #expect(try index.visibleNodes(collapsed: [], query: S.nested.name).isEmpty)
        #expect(!index.contains(projectID: S.twin.id, in: S.root.id))
        #expect(throws: Problem.self) {
            try index.page(selection: .project(S.twin.id), scope: .all, collapsed: [], now: now)
        }
    }

    @Test("日报周报的明细、计划分母、可选待办和写作素材均在统计前排除范围外任务")
    func reports() throws {
        let day = try WorkDay.make(items: items, catalog: catalog, filter: S.mixed, date: start,
                                   now: now, workScope: S.scope)
        #expect(day.completed.count == 2 && day.pending.isEmpty && day.overdue.isEmpty && day.upcoming.isEmpty)
        let daily = WorkDayReport(day: day, documents: [:], summary: "")
        let options = WorkDayOptions(includePending: true, includeUpcoming: true)
        let week = try WorkWeek.make(items: items, catalog: catalog, filter: S.mixed, start: start,
                                     now: now, workScope: S.scope)
        #expect(week.stats.total == 2 && week.stats.finished == 2)
        #expect(week.completed.count == 2 && week.overdue.isEmpty && week.upcoming.isEmpty)
        let weekly = WorkWeekReport(week: week)
        #expect(weekly.customerCount == 1 && weekly.projectCount == 1)
        let draft = WorkWeekDraft(start: start, includeOverdue: true, includeUpcoming: true, includeNames: true)
        let documents = try [daily.make(options: options).markdown, weekly.make(draft).markdown]
        let material = try [daily.writingMaterial(options: options), weekly.writingMaterial(draft)]
        #expect(documents.allSatisfy { $0.contains(PlanReport.Format.workScope) })
        for text in documents + material {
            #expect(text.contains(S.actual) && text.contains(S.local))
            #expect(!text.contains(S.omitted) && !text.contains(S.nested.name))
        }
        #expect(throws: Problem.self) {
            try WorkWeek.make(items: items, catalog: catalog, filter: S.rejected, start: start,
                              now: now, workScope: S.scope)
        }
    }

    @Test("失效目录和跨项目父子关系均不能通过排除规则绕过完整性校验")
    func invalid() throws {
        let invalid = PlanWorkScope(excludedFolders: [S.missingFolder])
        let broken = S.catalog(items, parents: [S.hiddenID: S.doneID])
        for (directory, work) in [(catalog, invalid), (broken, S.scope)] {
            #expect(throws: Problem.self) { try OmniTodayIndex(catalog: directory, items: items, workScope: work) }
            #expect(throws: Problem.self) { try OmniProjectIndex(catalog: directory, items: items, workScope: work) }
            #expect(throws: Problem.self) {
                try WorkDay.make(items: items, catalog: directory, filter: S.mixed, date: start, now: now, workScope: work)
            }
        }
    }

    @Test("报告绑定当前工作范围和计划版本，范围改变后旧日报周报停止输出")
    @MainActor func revision() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let store = PlanStore(home: home)
        let records = [
            OmniPlanRecord(id: S.doneID, title: S.actual, project: S.visiblePath, tags: [], planned: start,
                           due: nil, completed: start, status: .completed),
            OmniPlanRecord(id: S.hiddenID, title: S.omitted, project: S.hiddenPath, tags: [], planned: start,
                           due: nil, completed: start, status: .completed)
        ]
        let source = OmniCatalog(folders: catalog.folders, projects: catalog.projects,
                                 taskIDs: records.map(\.id), parents: [:])
        try store.mergeSnapshot(.init(items: records, catalog: source), links: [], at: now)
        var preferences = store.preferences
        preferences.workScope = S.scope
        try store.configure(preferences)
        let daily = try WorkDayInput(store: store, filter: .init(), shelves: [], now: now)
        let day = try daily.load(date: start)
        let weekly = try WorkWeekInput(store: store, filter: .init(), now: now)
        let week = try WorkWeekPage(input: weekly, start: start, filter: weekly.filter)
        #expect(day.day.completed.map(\.title) == [S.actual] && week.week.completed.map(\.title) == [S.actual])
        #expect(try weekly.choices().0.projects.map(\.id) == [S.visible.id])
        preferences.workScope = .init()
        try store.configure(preferences)
        #expect(throws: Problem.self) {
            try daily.verifyOutput(store: store, page: day, draft: .init(date: start), current: [])
        }
        #expect(throws: Problem.self) {
            try weekly.verifyOutput(store: store, page: week, draft: .init(start: start), filter: weekly.filter)
        }
        let reset = try WorkDayInput(store: store, filter: .init(), shelves: [], now: now)
        #expect(try reset.load(date: start).day.completed.count == records.count)
    }
}
