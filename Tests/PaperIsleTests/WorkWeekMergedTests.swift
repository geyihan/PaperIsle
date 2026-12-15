import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("多客户工作周报取数与成果顺序")
struct WorkWeekMergedTests {
    private typealias Filter = OmniTodayIndex.Filter
    private enum S {
        static let start = "2026-12-28", end = "2027-01-04"
        static let steps: TimeInterval = 1
        static let first = OmniCatalog.Folder(id: "folderFirst", name: "书屋", parentID: nil)
        static let second = OmniCatalog.Folder(id: "folderSecond", name: first.name, parentID: nil)
        static let inner = OmniCatalog.Folder(id: "inner", name: "活动区", parentID: first.id)
        static let leaf = OmniCatalog.Folder(id: "leaf", name: "展架", parentID: inner.id)
        static let vacant = OmniCatalog.Folder(id: "vacant", name: "空白展台", parentID: nil)
        static let root = OmniCatalog.Project(id: "root", name: "常规工作", folderID: nil)
        static let a = PlanFacet(id: "projectA", path: [first.name, "新书"])
        static let b = PlanFacet(id: "projectB", path: a.path)
        static let c = PlanFacet(id: "projectC", path: [first.name, inner.name, leaf.name, "海报"])
        static let d = PlanFacet(id: "projectD", path: [first.name, inner.name, "导览"])
        static let old = PlanFacet(id: c.id, path: ["旧目录", "旧项目"])
        static let tagRoot = PlanFacet(id: "rootTag", path: ["校对流程"])
        static let tag = PlanFacet(id: "selectedTag", path: tagRoot.path + ["待核对"])
        static let folders: Set<String> = [first.id, second.id]
        static let mixed = Filter(sources: .all)
        static let local = "整理展位", markdown = "文档任务", hidden = "未提交"
        static let query = "单页设计", count = "已选 2 个客户", keyword = "关键词筛选"
        static let broken = "bad/id", stale = "stale", extra = 1

        static func item(_ id: String, _ project: PlanFacet?, planned: Date? = nil,
                         done: Date? = nil, due: Date? = nil, tags: [PlanFacet] = []) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, status: done == nil ? .todo : .done,
                     planned: planned, completed: done, due: due, project: project, tags: tags, remoteID: id)
        }

        static func directory(_ items: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
            OmniCatalog(folders: [first, second, inner, leaf, vacant],
                        projects: [.init(id: a.id, name: a.name, folderID: first.id),
                                   .init(id: b.id, name: b.name, folderID: second.id),
                                   .init(id: c.id, name: c.name, folderID: leaf.id),
                                   .init(id: d.id, name: d.name, folderID: inner.id), root],
                        taskIDs: items.filter { !$0.missing }.compactMap(\.remoteID), parents: parents,
                        tags: [tagRoot, tag], plannedDates: [:], displayOnly: [])
        }
    }

    private let start: Date, end: Date
    init() throws {
        start = try WeekPolicy.decode(S.start)
        end = try WeekPolicy.decode(S.end)
    }

    private func report(_ rows: [PlanItem], folders: Set<String>? = S.folders, filter: Filter = .init(),
                        work: PlanWorkScope = .init(), parents: [String: String] = [:]) throws -> WorkWeek {
        try WorkWeek.make(items: rows, catalog: S.directory(rows, parents: parents), filter: filter,
                          start: start, now: end, workScope: work, reportFolders: folders)
    }

    @Test("同名客户和父子目录按最近勾选祖先去重，合并计划、实际、逾期和下周使用同一范围")
    func branches() throws {
        let a = S.item("first", S.a, planned: start, done: start)
        let b = S.item("second", S.b, done: start)
        let c = S.item("nested", S.c, planned: end, done: start)
        let pending = S.item("todo", S.d, planned: start)
        let late = S.item("late", S.c, planned: end, due: start)
        let inbox = S.item("inbox", nil, planned: start, done: start)
        let root = S.item("outside", PlanFacet(id: S.root.id, path: [S.root.name]), planned: end, due: start)
        let rows = [a, b, c, pending, late, inbox, root]
        let folders = S.folders.union([S.inner.id])
        let week = try report(rows, folders: folders)
        #expect(week.reportFolders == folders && week.completed == [a, b, c])
        #expect(week.stats == PlanStats([a, pending]))
        #expect(week.carried == 1 && week.unscheduled == 1)
        #expect(week.overdue == [late] && week.upcoming == [late])
        #expect(week.groups.map(\.id) == [S.first.id, S.second.id, S.inner.id])
        #expect(week.customer(for: late)?.id == S.inner.id)
        let outer = try report(rows)
        #expect(outer.groups.map(\.count) == [2, 1])
        #expect(outer.customer(for: c)?.id == S.first.id && outer.customer(for: late)?.id == S.first.id)
        let leaf = try report(rows, folders: folders.union([S.leaf.id]))
        #expect(leaf.customer(for: c)?.id == S.leaf.id && leaf.completed == week.completed)
        let scoped = try report(rows, work: .init(excludedFolders: [S.inner.id], excludedProjects: [S.b.id]))
        #expect(scoped.completed == [a] && scoped.stats == PlanStats([a]))
        #expect(scoped.overdue.isEmpty && scoped.upcoming.isEmpty)
        #expect(scoped.scope.contains(PlanReport.Format.workScope))
    }

    @Test("混合来源只按当前项目 ID 归属，目录改名和搜索不引入范围外任务")
    func sources() throws {
        let remote = S.item("remote", S.a, done: start)
        let local = PlanItem(title: S.local, status: .done, planned: start, completed: start, project: S.old)
        let markdown = PlanItem(title: S.markdown, origin: .markdown, status: .done, completed: start,
                                key: EntryKey(library: UUID(), document: UUID()), project: S.b,
                                markdown: .init(line: S.extra, text: S.hidden, heading: nil))
        let unknown = PlanItem(title: S.hidden, status: .done, completed: start,
                               project: .init(id: S.stale, path: S.a.path))
        let rows = [remote, local, markdown, unknown]
        let mixed = try report(rows, filter: S.mixed)
        #expect(mixed.completed.map(\.id) == [remote.id, local.id, markdown.id])
        #expect(mixed.completed.first { $0.id == local.id }?.project == S.c && local.project == S.old)
        #expect(mixed.customer(for: local)?.id == S.first.id && mixed.customer(for: markdown)?.id == S.second.id)
        #expect(mixed.stats.total == 1 && mixed.stats.finished == 1)
        #expect(try report(rows).completed == [remote])
        var filter = S.mixed
        filter.query = S.old.name
        #expect(try report(rows, filter: filter).completed.isEmpty)
        filter.query = S.c.name
        #expect(try report(rows, filter: filter).completed.map(\.id) == [local.id])
        filter = S.mixed
        let one = try report(rows, folders: [S.first.id], filter: filter)
        let single = try report(rows, folders: nil, filter: .init(folderID: S.first.id, sources: .all))
        #expect(one.completed == single.completed && one.stats == single.stats)
        #expect(single.reportFolders == nil && single.scope.contains(S.first.name))
        #expect(!one.scope.contains(S.first.name))
    }

    @Test("客户合并后项目、标签和父任务关键词继续取交集，范围不含路径、ID 或查询原文")
    func search() throws {
        var parent = S.item("parent", S.c)
        parent.title = S.query
        let found = S.item("found", S.c, done: start, tags: [S.tag])
        let rows = [parent, found, S.item("unrelated", S.c, done: start, tags: [S.tag]),
                    S.item("untagged", S.c, done: start), S.item("other", S.b, done: start, tags: [S.tag])]
        let filter = Filter(query: S.query, project: .project(S.c.id), tag: .tag(S.tag.id), sources: .all)
        let week = try report(rows, filter: filter, parents: ["found": "parent", "untagged": "parent"])
        #expect(week.completed == [found])
        let publicTerms = [S.count, S.keyword, S.tag.name, S.c.name, CustomerSources.all.label]
        let privateTerms = [S.query, S.first.name, S.inner.name, S.leaf.name, S.tagRoot.name, S.c.id, S.tag.id,
                            S.first.id, S.second.id, PlanPolicy.separator]
        #expect(publicTerms.allSatisfy { week.scope.contains($0) })
        #expect(privateTerms.allSatisfy { !week.scope.contains($0) })
        let day = try WorkDay.make(items: rows, catalog: S.directory(rows), filter: .init(
            project: .project(S.c.id), tag: .tag(S.tag.id), folderID: S.first.id), date: start, now: end)
        #expect(day.scope.contains(S.c.fullName) && day.scope.contains(S.tag.fullName))
    }

    @Test("筛选项目和当日行仅在有效客户内，空分支不回退到全部，普通入口仍可查看收件箱")
    func chooser() throws {
        let a = S.item("one", S.a, done: start)
        let b = S.item("two", S.b, done: start)
        let c = S.item("three", S.c, done: start)
        let inbox = S.item("inbox", nil, done: start)
        let rows = [a, b, c, inbox]
        let index = try OmniTodayIndex(catalog: S.directory(rows), items: rows,
                                      workScope: .init(excludedProjects: [S.d.id]))
        let page = try index.page(now: start, filter: S.mixed, reportFolders: [S.first.id, S.inner.id])
        #expect(Set(page.projects.map(\.id)) == [S.a.id, S.c.id])
        #expect(page.projectLabel(S.b.id) == nil && !page.selection.allowsInbox)
        #expect(page.rows(in: .completed).map(\.id) == [a.id, c.id])
        let empty = try index.page(now: start, reportFolders: [S.vacant.id])
        #expect(!empty.unavailable && empty.completed == 0 && empty.projects.isEmpty)
        let emptyWeek = try report(rows, folders: [S.vacant.id])
        #expect(emptyWeek.stats == PlanStats() && emptyWeek.groups.isEmpty)
        let ordinary = try index.page(now: start, filter: .init(project: .inbox))
        #expect(ordinary.selection.allowsInbox && ordinary.rows(in: .completed).map(\.id) == [inbox.id])
        let invalid = try index.page(now: start, filter: .init(project: .project(S.b.id)), reportFolders: [S.first.id])
        #expect(invalid.projectUnavailable && invalid.completed == 0)
    }

    @Test("拒绝空集、无效或过量标识、已失效目录、收件箱、单选叠加及不匹配的来源和项目")
    func invalid() throws {
        let rows = [S.item("row", S.a, done: start)]
        let index = try OmniTodayIndex(catalog: S.directory(rows), items: rows)
        let boundary = Set((0..<PlanPolicy.maxPreferences).map(String.init))
        try WorkWeek.validateFolders(boundary, filter: S.mixed)
        let invalid: [Set<String>] = [[], [S.first.id, S.broken], [S.first.id, S.stale],
                                      [""], boundary.union([S.first.id])]
        for folders in invalid {
            #expect(throws: Problem.self) { try report(rows, folders: folders) }
            #expect(throws: Problem.self) { try index.page(now: start, reportFolders: folders) }
        }
        for filter in [Filter(project: .inbox), .init(folderID: S.first.id)] {
            #expect(throws: Problem.self) { try report(rows, filter: filter) }
            #expect(throws: Problem.self) { try index.page(now: start, filter: filter, reportFolders: S.folders) }
        }
        #expect(throws: Problem.self) { try report(rows, folders: nil, filter: S.mixed) }
        #expect(throws: Problem.self) { try report(rows, folders: [S.first.id], filter: .init(project: .project(S.b.id))) }
        #expect(throws: Problem.self) { try report(rows, work: .init(excludedFolders: [S.second.id])) }
        #expect(throws: Problem.self) { try report(rows, filter: .init(tag: .tag(S.stale))) }
    }

    @Test("精选按入选任务的首次出现重新排列客户与项目，拒绝未知或待办 ID，不影响全周数字")
    func highlights() throws {
        let hidden = S.item("hidden", S.a, planned: start, done: start.addingTimeInterval(S.steps))
        let first = S.item("visible", S.b, done: start)
        let inner = S.item("nested", S.c, done: start)
        let last = S.item("last", S.a, done: start)
        let pending = S.item("pending", S.a, planned: end, due: start)
        let week = try report([first, inner, last, hidden, pending])
        #expect(try week.highlightedGroups(nil).map(\.id) == [S.first.id, S.second.id])
        #expect(try week.highlightedGroups([]).isEmpty)
        let result = try week.highlightedGroups([last.id, first.id, inner.id])
        #expect(result.map(\.id) == [S.second.id, S.first.id])
        #expect(result.last?.projects.map(\.id) == [S.c.id, S.a.id])
        #expect(result.flatMap(\.projects).flatMap(\.items) == [first, inner, last])
        #expect(week.completed == [hidden, first, inner, last] && week.stats.total == 1)
        #expect(throws: Problem.self) { try week.highlightedGroups([first.id, pending.id]) }
        #expect(throws: Problem.self) { try week.highlightedGroups([UUID()]) }
        #expect(throws: Problem.self) { try week.highlightedGroups(Set(week.completed.map(\.id)).union([pending.id])) }
    }
}
