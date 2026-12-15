import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作负荷的待办范围与有效排期")
struct WorkloadScopeTests {
    private enum Sample {
        static let day = "2026-12-14", hour = 15, line = 1
        static let folder = OmniCatalog.Folder(id: "root", name: "展览", parentID: nil)
        static let branch = OmniCatalog.Folder(id: "child", name: "展区", parentID: folder.id)
        static let outside = OmniCatalog.Folder(id: "outside", name: branch.name, parentID: nil)
        static let project = OmniCatalog.Project(id: "first", name: "布展", folderID: branch.id)
        static let other = OmniCatalog.Project(id: "second", name: project.name, folderID: branch.id)
        static let foreign = OmniCatalog.Project(id: "third", name: project.name, folderID: outside.id)
        static let main = PlanFacet(id: project.id, path: [folder.name, branch.name, project.name])
        static let peer = PlanFacet(id: other.id, path: main.path)
        static let old = PlanFacet(id: project.id, path: ["原名称"])
        static let root = PlanFacet(id: "rootTag", path: ["文稿"])
        static let leaf = PlanFacet(id: "leaf", path: root.path + ["校对"])
        static let print = PlanFacet(id: "print", path: ["印刷"])
        static let parent = "parent", child = "child", grandchild = "grandchild", cleared = "cleared"
        static let missing = "missing", cancelled = "cancelled", invalid = "invalid id"
        static let selectedTags = "已选 2 个标签"
        static let firstPath = main.fullName + "（1）", secondPath = main.fullName + "（2）"

        static func task(_ id: String, project: PlanFacet = main, tags: [PlanFacet] = []) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, project: project, tags: tags, remoteID: id)
        }

        static func catalog(_ items: [PlanItem], parents: [String: String] = [:],
                            times: [String: Date] = [:]) -> OmniCatalog {
            OmniCatalog(folders: [folder, branch, outside], projects: [project, other, foreign],
                        taskIDs: items.filter { !$0.missing }.compactMap(\.remoteID), parents: parents,
                        tags: [root, leaf, print], plannedDates: times, displayOnly: [])
        }
    }

    private typealias S = Sample
    private let day: Date, next: Date, time: Date

    init() throws {
        let start = try WeekPolicy.decode(S.day)
        day = start
        next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
        time = try #require(PlanPolicy.calendar.date(byAdding: .hour, value: S.hour, to: start))
    }

    private func scope(_ items: [PlanItem], catalog: OmniCatalog? = nil,
                       preferences: PlanPreferences = .init(), filter: PlanFilter = .init()) throws -> WorkloadScope {
        try WorkloadScope(items: items, catalog: catalog, preferences: preferences, filter: filter)
    }

    @Test("仅保留待办与进行中，跨日期、临时、未排期与无目录的缓存任务都按自身排期")
    func pendingOnly() throws {
        let local = PlanItem(title: S.parent, status: .doing, planned: next, original: day, extra: true)
        let note = PlanItem(title: S.child, origin: .markdown, planned: day,
                            key: .init(library: UUID(), document: UUID()),
                            markdown: .init(line: S.line, text: S.child, heading: nil))
        var cached = S.task(S.parent)
        cached.planned = day
        cached.remotePlan = day
        let waiting = S.task(S.child)
        var missing = S.task(S.missing)
        missing.missing = true
        let inputs = [local, note, cached, waiting, missing, PlanItem(title: S.parent, status: .done, completed: day),
                      PlanItem(title: S.cancelled, status: .cancelled, planned: day)]
        for mode in PlanScope.allCases {
            let result = try scope(inputs, filter: .init(scope: mode, focus: day, reviewDay: true, showCancelled: true))
            #expect(result.rows.map(\.item) == [local, note, cached, waiting])
            #expect(result.rows.map { $0.schedule?.day } == [next, day, day, nil])
            #expect(result.rows.allSatisfy { $0.schedule?.inherited != true && $0.schedule?.time == nil })
            #expect(result.rows.first?.path == PlanGroup.project.unassigned)
        }
        let markdown = try scope(inputs, filter: .init(source: .markdown))
        #expect(markdown.rows.map(\.id) == [note.id] && markdown.label.contains(PlanOrigin.markdown.label))
        #expect(try scope([]).rows.isEmpty)
    }

    @Test("先解析全部父子关系，标签外的上级仍传递精确时刻，改期、清空和取消切断旧时刻")
    func inheritedSchedules() throws {
        var parent = S.task(S.parent)
        parent.planned = day
        parent.remotePlan = day
        let child = S.task(S.child, tags: [S.leaf])
        let descendant = S.task(S.grandchild, tags: [S.leaf])
        var cleared = S.task(S.cleared, tags: [S.leaf])
        cleared.remotePlan = day
        let parents = [S.child: S.parent, S.grandchild: S.child, S.cleared: S.parent]
        func page(_ root: PlanItem, tags: Set<String> = []) throws -> [WorkloadScope.Row] {
            let items = [descendant, child, cleared, root]
            let catalog = S.catalog(items, parents: parents, times: [S.parent: time, S.cleared: time])
            return try scope(items, catalog: catalog, filter: .init(selected: tags)).rows
        }
        let all = try page(parent)
        #expect(all.map(\.id) == [descendant.id, child.id, cleared.id, parent.id])
        #expect(all.last?.schedule == OmniPlanSchedule(day: day, time: time, inherited: false))
        let visible = try page(parent, tags: [S.leaf.id])
        #expect(visible.map(\.item) == [descendant, child, cleared])
        #expect(visible.first?.schedule == OmniPlanSchedule(day: day, time: time, inherited: true))
        #expect(visible.last?.schedule == nil)
        parent.planned = next
        let moved = try page(parent)
        #expect(moved.first?.schedule == OmniPlanSchedule(day: next, time: nil, inherited: true))
        parent.status = .cancelled
        let detached = try page(parent)
        #expect(detached.map(\.item) == [descendant, child, cleared])
        #expect(detached.allSatisfy { $0.schedule == nil })
    }

    @Test("客户与工作范围取交集，当前目录更名只改展示，同路径按项目区分")
    func currentDirectory() throws {
        let local = PlanItem(title: S.child, project: S.old, tags: [S.leaf])
        let first = S.task(S.parent, tags: [S.leaf])
        let second = S.task(S.child, project: S.peer, tags: [S.leaf])
        let outside = PlanItem(title: S.parent, project: .init(id: S.foreign.id, path: S.main.path), tags: [S.leaf])
        let untagged = PlanItem(title: S.child, project: S.main)
        let items = [second, first, local, outside, untagged]
        let catalog = S.catalog(items)
        var filter = PlanFilter(customer: .init(folderID: S.branch.id, tagID: S.leaf.id))
        let remote = try scope(items, catalog: catalog, filter: filter)
        #expect(remote.rows.map(\.item) == [second, first])
        #expect(remote.rows.map(\.path) == [S.secondPath, S.firstPath])
        #expect(remote.label.contains(PlanOrigin.omniFocus.label) && remote.label.contains(S.leaf.fullName))
        filter.customer?.sources = .all
        let mixed = try scope(items, catalog: catalog, filter: filter)
        #expect(mixed.rows.map(\.path) == [S.secondPath, S.firstPath, S.firstPath])
        #expect(mixed.rows.last?.item.project == S.old)
        let work = PlanWorkScope(includedFolders: [S.folder.id], excludedProjects: [S.other.id])
        let restricted = try scope(items, catalog: catalog, preferences: .init(workRules: work), filter: filter)
        #expect(restricted.rows.map(\.item) == [first, local])
        #expect(restricted.rows.allSatisfy { $0.path == S.main.fullName })
        #expect(restricted.label.contains(PlanReport.Format.scope))
        #expect(restricted.label.contains(PlanReport.Format.workScope))
        #expect(restricted.label.contains([S.folder.name, S.branch.name].joined(separator: PlanPolicy.separator)))
        filter.customer?.projectID = S.other.id
        #expect(throws: Problem.self) {
            try scope(items, catalog: catalog, preferences: .init(workRules: work), filter: filter)
        }
    }

    @Test("多选、隐藏、折叠、失效分组和未归类与日历使用同一判断，命中多项只计一次")
    func groupParity() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        let both = PlanItem(title: S.child, planned: day, key: key, project: S.main, tags: [S.leaf, S.print])
        let leaf = PlanItem(title: S.parent, planned: day, project: S.peer, tags: [S.leaf])
        let root = PlanItem(title: S.grandchild, planned: day, key: key, tags: [S.root])
        let none = PlanItem(title: S.cleared, planned: day)
        let items = [both, leaf, root, none]
        let branch = try #require(PlanTagTree(items).parent[S.leaf.id])
        let group = PlanPreferences(collapsed: [branch])
        let hidden = PlanPreferences(hidden: [S.leaf.id], collapsed: [branch])
        func check(_ preferences: PlanPreferences, _ selected: Set<String>, _ expected: [PlanItem]) throws {
            let filter = PlanFilter(scope: .day, focus: day, selected: selected)
            let workload = try scope(items, preferences: preferences, filter: filter)
            let calendar = try PlanProjection.make(items: items, preferences: preferences, filter: filter)
            #expect(workload.rows.map(\.item) == expected)
            #expect(Set(workload.rows.map(\.id)) == Set(calendar.rows.map(\.id)))
        }
        try check(group, [branch, S.print.id], [both, leaf, root])
        try check(group, [S.leaf.id], [])
        try check(hidden, [branch], [root])
        try check(hidden, [S.leaf.id], items)
        try check(hidden, [PlanProjection.unassigned], [none])
        try check(.init(group: .library), [key.library.uuidString], [both, root])
        try check(.init(group: .library), [PlanProjection.unassigned], [leaf, none])
        try check(.init(group: .project), [S.project.id, S.other.id], [both, leaf])
        try check(.init(group: .project), [PlanProjection.unassigned], [root, none])
        try check(.init(group: .project), [S.missing], [])
        let selected = try scope(items, preferences: group, filter: .init(selected: [branch, S.print.id]))
        #expect(selected.label.contains(S.selectedTags))
    }

    @Test("目录缺失时允许精确排除项目，拒绝依赖目录的规则、不相容来源和过期客户")
    func unavailableRules() throws {
        let item = PlanItem(title: S.child, project: S.main)
        let project = PlanPreferences(workRules: .init(excludedProjects: [S.project.id]))
        #expect(try scope([item], preferences: project).rows.isEmpty)
        let folder = PlanPreferences(workRules: .init(excludedFolders: [S.folder.id]))
        #expect(throws: Problem.self) { try scope([item], preferences: folder) }
        let customer = OmniCustomerScope(folderID: S.folder.id)
        #expect(throws: Problem.self) { try scope([item], filter: .init(customer: customer)) }
        #expect(throws: Problem.self) {
            try scope([item], catalog: S.catalog([]), filter: .init(source: .local, customer: customer))
        }
        #expect(throws: Problem.self) {
            try scope([item], catalog: S.catalog([]), filter: .init(customer: .init(folderID: S.missing)))
        }
    }

    @Test("过滤前校验全量任务、身份、目录与筛选输入，隐藏的坏数据不能绕过检查")
    func invalidInputs() throws {
        let item = S.task(S.child)
        var duplicate = S.task(S.child)
        duplicate.missing = true
        let hidden = PlanFilter(source: .local)
        #expect(throws: Problem.self) { try scope([item, duplicate], filter: hidden) }
        #expect(throws: Problem.self) { try scope([item, item]) }
        #expect(throws: Problem.self) { try scope([S.task(S.invalid)], filter: hidden) }
        #expect(throws: Problem.self) { try scope([PlanItem(title: "", status: .cancelled)]) }
        #expect(throws: Problem.self) { try scope([item], catalog: S.catalog([]), filter: hidden) }
        #expect(throws: Problem.self) { try scope([item], catalog: S.catalog([item], parents: [S.child: S.child])) }
        #expect(throws: Problem.self) { try scope([item], filter: .init(selected: [S.invalid])) }
        #expect(throws: Problem.self) { try scope(Array(repeating: item, count: PlanPolicy.maxItems + 1)) }
    }

    @Test("取消的请求不返回部分结果")
    func cancelled() async {
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try self.scope([S.task(S.parent)])
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
