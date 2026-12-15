import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作范围与日历、甘特图")
struct WorkScopeProjectionTests {
    private enum Sample {
        static let monday = "2026-12-14"
        static let branch = OmniCatalog.Folder(id: "books", name: "书店", parentID: nil)
        static let nested = OmniCatalog.Folder(id: "hall", name: "会场", parentID: branch.id)
        static let outside = OmniCatalog.Folder(id: "other", name: branch.name, parentID: nil)
        static let kept = OmniCatalog.Project(id: "kept", name: "新书", folderID: branch.id)
        static let blocked = OmniCatalog.Project(id: "blocked", name: "备选", folderID: nested.id)
        static let other = OmniCatalog.Project(id: "namesake", name: kept.name, folderID: outside.id)
        static let home = PlanFacet(id: kept.id, path: [branch.name, kept.name])
        static let hidden = PlanFacet(id: blocked.id, path: [branch.name, nested.name, blocked.name])
        static let namesake = PlanFacet(id: other.id, path: home.path)
        static let tag = PlanFacet(id: "tag", path: ["出版"])
        static let childTag = PlanFacet(id: "tagChild", path: tag.path + ["校对"])
        static let removedTag = PlanFacet(id: "tagHidden", path: ["内部"])
        static let rules = PlanWorkScope(includedFolders: [branch.id], excludedFolders: [nested.id])
        static let options = PlanPreferences(group: .project, workRules: rules)
        static let visible = "印制目录", removed = "布置展台", unscheduled = "后续安排", cancelled = "取消展览"
        static let parent = "parent", child = "child", foreign = "foreign"
        static let extra = "extra", firstLine = 1

        static func remote(_ id: String, project: PlanFacet, day: Date?, tag: PlanFacet) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, planned: day, project: project, tags: [tag], remoteID: id)
        }

        static func catalog(_ items: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
            OmniCatalog(folders: [branch, nested, outside], projects: [kept, blocked, other],
                        taskIDs: items.filter { !$0.missing }.compactMap(\.remoteID), parents: parents,
                        tags: [tag, childTag, removedTag], plannedDates: [:], displayOnly: [])
        }
    }
    private typealias S = Sample
    private let day: Date, period: GanttPeriod

    init() throws {
        day = try WeekPolicy.decode(S.monday)
        period = try GanttPeriod(focus: day, zoom: .day, now: day)
    }

    private func chart(_ items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences = S.options,
                       filter: PlanFilter? = nil) throws -> GanttProjection {
        try GanttProjection.make(items: items, catalog: catalog, preferences: preferences,
                                 filter: filter ?? .init(focus: day), interval: period.interval, now: day)
    }

    @Test("工作范围先于日周月、未排期、实时复盘和取消计数，导出和写作使用相同结果")
    func calendar() throws {
        let keep = PlanItem(title: S.visible, status: .done, planned: day, completed: day, project: S.home)
        let free = PlanItem(title: S.unscheduled, project: S.home)
        let items = [keep, free, PlanItem(title: S.removed, planned: day, project: S.hidden),
                     PlanItem(title: S.removed, project: S.namesake),
                     PlanItem(title: S.cancelled, status: .cancelled, planned: day, project: S.hidden),
                     PlanItem(title: S.removed, planned: day)]
        for scope in PlanScope.allCases {
            let filter = PlanFilter(scope: scope, focus: day)
            let page = try PlanProjection.make(items: items, preferences: S.options, filter: filter,
                                               catalog: S.catalog(items))
            let expected = scope == .unscheduled ? free : keep
            #expect(page.rows == [expected] && page.stats == PlanStats([expected]))
            #expect(page.count == page.rows.count && page.hiddenCancelled == .zero)
            #expect(page.chooserBuckets.map(\.id) == [S.home.id])
            let text = try PlanReport.make(page: page, filter: filter, group: .project).markdown
            #expect(text.contains(expected.title) && text.contains(PlanReport.Format.workScope))
            #expect(!text.contains(S.removed) && !text.contains(S.cancelled))
            if scope == .day || scope == .week {
                let material = try PlanReport.writingMaterial(page: page, filter: filter)
                #expect(material.contains(expected.title) && !material.contains(S.removed))
            }
        }
    }

    @Test("按项目排除同时覆盖同步、本机、文档待办，同名项目与无项目任务保留")
    func identities() throws {
        let options = PlanPreferences(group: .project, workRules: .init(excludedProjects: [S.home.id]))
        let kept = PlanItem(title: S.visible, planned: day, project: S.namesake)
        let inbox = PlanItem(title: S.extra, planned: day)
        let document = PlanItem(title: S.removed, origin: .markdown, planned: day,
                                key: EntryKey(library: UUID(), document: UUID()), project: S.home,
                                markdown: .init(line: S.firstLine, text: S.removed, heading: nil))
        let items = [kept, inbox, document, PlanItem(title: S.removed, planned: day, project: S.home),
                     S.remote(S.parent, project: S.home, day: day, tag: S.removedTag)]
        let filter = PlanFilter(focus: day)
        for catalog in [S.catalog(items), nil] {
            let page = try PlanProjection.make(items: items, preferences: options, filter: filter, catalog: catalog)
            #expect(!page.workNeedsCatalog && Set(page.rows.map(\.id)) == [kept.id, inbox.id])
            let gantt = try chart(items, catalog: catalog, preferences: options)
            #expect(Set(gantt.projects.flatMap(\.rows).map(\.id)) == [kept.id, inbox.id])
        }
    }

    @Test("已排除的项目不贡献标签和父子行，限定客户与折叠标签仍能找到跟随排期的子项")
    func hierarchy() throws {
        let parent = S.remote(S.parent, project: S.home, day: day, tag: S.childTag)
        let child = S.remote(S.child, project: S.home, day: nil, tag: S.childTag)
        let foreign = S.remote(S.foreign, project: S.hidden, day: day, tag: S.removedTag)
        let items = [parent, child, foreign]
        let catalog = S.catalog(items, parents: [S.child: S.parent])
        var options = PlanPreferences(hideEmpty: false, workRules: S.rules)
        var filter = PlanFilter(focus: day)
        let initial = try PlanProjection.make(items: items, preferences: options, filter: filter, catalog: catalog)
        #expect(initial.tree.tags.map(\.id) == [S.childTag.id])
        #expect(!initial.chooserBuckets.contains { $0.id == S.removedTag.id })
        let branch = try #require(initial.tree.parent[S.childTag.id])
        options.collapsed = [branch]
        filter.customer = .init(folderID: S.branch.id, sources: .all)
        filter.selected = [branch]
        let page = try PlanProjection.make(items: items, preferences: options, filter: filter, catalog: catalog)
        #expect(page.rows == [parent])
        #expect(page.days.flatMap(\.outline.rows).map(\.id) == [parent.id, child.id])
        let projection = try chart(items, catalog: catalog, preferences: options, filter: filter)
        let project = try #require(projection.projects.first)
        #expect(projection.projects.count == 1 && project.total == 1)
        #expect(project.rows.map(\.id) == [parent.id, child.id] && project.rows.last?.inherited == true)
    }

    @Test("目录不可用或客户已排除时拒绝放宽范围，仍校验不在当前范围内的完整目录")
    func unavailable() throws {
        let item = S.remote(S.foreign, project: S.hidden, day: day, tag: S.removedTag)
        let catalog = S.catalog([item])
        let stale = PlanFilter(scope: .month, focus: day, customer: .init(folderID: S.nested.id))
        let ordinary = PlanFilter(scope: .month, focus: day)
        for (directory, filter) in [(nil as OmniCatalog?, ordinary), (catalog, stale), (S.catalog([]), ordinary)] {
            #expect(throws: Problem.self) {
                try PlanProjection.make(items: [item], preferences: S.options, filter: filter, catalog: directory)
            }
            #expect(throws: Problem.self) { try chart([item], catalog: directory, filter: filter) }
        }
    }

    @Test("范围收窄后临时选择不扩大，不向排除项目新建，失效选项不泄露项目路径")
    func staleSelection() throws {
        let kept = PlanItem(title: S.visible, planned: day, project: S.home)
        let hidden = PlanItem(title: S.removed, planned: day, project: S.hidden)
        let items = [kept, hidden]
        let catalog = S.catalog(items)
        let filter = PlanFilter(focus: day, selected: [S.hidden.id])
        let page = try PlanProjection.make(items: items, preferences: S.options, filter: filter, catalog: catalog)
        #expect(page.rows.isEmpty && page.selected == filter.selected)
        #expect(!page.chooserBuckets.contains { $0.path.contains(S.blocked.name) })
        let projection = try chart(items, catalog: catalog)
        let stale = GanttSelection(projects: [S.hidden.id, GanttProjection.unassignedKey(for: .local)])
        let blocked = try GanttListing(period: period, projection: projection, selection: stale)
        #expect(blocked.lines.isEmpty && blocked.creationProjects == nil)
        #expect(try blocked.locate(hidden.id, in: projection, selection: stale) == .outside)
        var mixed = stale
        mixed.projects.insert(S.home.id)
        let visible = try GanttListing(period: period, projection: projection, selection: mixed)
        #expect(visible.creationProjects == [S.home.id])
    }

    @Test("甘特图恢复操作保留工作范围之外的隐藏记录，错误标识和合并超限整批拒绝")
    func visibility() throws {
        let item = PlanItem(title: S.visible, planned: day, project: S.home)
        let projection = try chart([item], catalog: S.catalog([]))
        let original = GanttVisibility(hidden: [S.home.id, S.hidden.id], hideCompleted: true)
        let list = try GanttListing(period: period, projection: projection, selection: .init(), visibility: original)
        #expect(list.visibility.hidden == [S.home.id] && list.reservedHidden == [S.hidden.id])
        #expect(list.hiddenIDs == [S.home.id] && list.lines.isEmpty)
        #expect(try list.merging(list.visibility) == original)
        #expect(try list.merging(.init()) == GanttVisibility(hidden: [S.hidden.id]))
        #expect(throws: Problem.self) { try list.merging(.init(hidden: [S.hidden.id])) }
        let many = Set((0..<PlanPolicy.maxPreferences).map(String.init))
        let full = try GanttListing(period: period, projection: projection, selection: .init(),
                                    visibility: .init(hidden: many))
        #expect(throws: Problem.self) { try full.merging(.init(hidden: [S.home.id])) }
    }
}
