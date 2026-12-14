import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("新建任务后的日历定位")
struct PlanCreationRevealTests {
    private enum Sample {
        static let start = "2026-12-14", next = DateComponents(year: 2027, month: 1, day: 5)
        static let title = "确认展位"
        static let folder = OmniCatalog.Folder(id: "expo", name: "书展", parentID: nil)
        static let project = OmniCatalog.Project(id: "booth", name: "布展", folderID: folder.id)
        static let primary = PlanFacet(id: project.id, path: [folder.name, project.name])
        static let secondary = PlanFacet(id: "stage", path: ["舞台"])
        static let tag = PlanFacet(id: "proof", path: ["出版", "校对"])
        static let parent = "root", child = "child"
        static let staleFolder = "retired"
    }

    private typealias S = Sample
    private let start: Date
    private let next: Date

    init() throws {
        start = try WeekPolicy.decode(S.start)
        next = try #require(PlanPolicy.calendar.date(from: S.next))
    }

    @Test("以实际保存的日期定位，保留日、周或月视图、来源与项目多选")
    func scheduled() throws {
        let draft = PlanItem(title: S.title, project: S.primary)
        var saved = draft
        saved.planned = next
        let preferences = PlanPreferences(group: .project)
        for scope in [PlanScope.day, .week, .month] {
            var filter = PlanFilter(scope: scope, focus: start, source: .local,
                                    selected: [S.primary.id, S.secondary.id], showCancelled: true)
            var expected = filter
            expected.focus = next
            let visible = try filter.revealCreated(draft, catalog: nil, items: [saved], preferences: preferences)
            #expect(visible)
            #expect(filter == expected)
            let page = try PlanProjection.make(items: [saved], preferences: preferences, filter: filter)
            #expect(page.rows == [saved])
        }
    }

    @Test("来源或项目不符时不改变筛选和日期，快照缺失或重复时失败")
    func mismatch() throws {
        let item = PlanItem(title: S.title, planned: next, project: S.primary)
        let preferences = PlanPreferences(group: .project)
        for initial in [PlanFilter(focus: start, source: .omniFocus, selected: [S.primary.id]),
                        PlanFilter(focus: start, source: .local, selected: [S.secondary.id])] {
            var filter = initial
            let visible = try filter.revealCreated(item, catalog: nil, items: [item], preferences: preferences)
            #expect(!visible)
            for snapshot in [[], [item, item]] {
                #expect(throws: Problem.self) {
                    try filter.revealCreated(item, catalog: nil, items: snapshot, preferences: preferences)
                }
            }
            #expect(filter == initial)
        }
    }

    @Test("未排期和排期互切时保留未关联知识库的筛选")
    func unscheduled() throws {
        let item = PlanItem(title: S.title)
        let scheduled = PlanItem(title: S.title, planned: next)
        let preferences = PlanPreferences(group: .library)
        var filter = PlanFilter(scope: .month, focus: start, selected: [PlanProjection.unassigned])
        let visible = try filter.revealCreated(item, catalog: nil, items: [item], preferences: preferences)
        #expect(visible)
        #expect(filter.scope == .unscheduled && filter.focus == start)
        let assigned = try filter.revealCreated(scheduled, catalog: nil, items: [scheduled], preferences: preferences)
        #expect(assigned)
        #expect(filter.scope == .week && filter.focus == next)
        #expect(filter.selected == [PlanProjection.unassigned])
    }

    @Test("折叠标签、隐藏子标签及过期子标签选择与日历筛选一致")
    func tagBranch() throws {
        let item = PlanItem(title: S.title, planned: next, tags: [S.tag])
        let branch = try #require(PlanTagTree([item]).parent[S.tag.id])
        for hidden in [false, true] {
            let preferences = PlanPreferences(hidden: hidden ? [S.tag.id] : [], collapsed: [branch])
            for choice in [branch, S.tag.id] where !hidden || choice == branch {
                var filter = PlanFilter(focus: start, selected: [choice])
                var projected = filter
                projected.focus = next
                let page = try PlanProjection.make(items: [item], preferences: preferences, filter: projected)
                let visible = try filter.revealCreated(item, catalog: nil, items: [item], preferences: preferences)
                #expect(visible == (!hidden && choice == branch))
                #expect(visible == page.rows.contains(item))
                #expect(filter.focus == (visible ? next : start))
                #expect(filter.selected == [choice])
            }
        }
    }

    @Test("客户视图只接受客户目录下的外部项目，本机同名分类和失效目录均不放宽范围")
    func customer() throws {
        let remote = PlanItem(title: S.title, origin: .omniFocus, planned: next,
                              project: S.primary, remoteID: S.parent)
        let local = PlanItem(title: S.title, planned: next, project: S.primary)
        let catalog = OmniCatalog(folders: [S.folder], projects: [S.project], taskIDs: [S.parent], parents: [:])
        let items = [remote, local]
        let customer = OmniCustomerScope(folderID: S.folder.id)
        let initial = PlanFilter(focus: start, customer: customer)
        var filter = initial
        let rejected = try filter.revealCreated(local, catalog: catalog, items: items, preferences: .init())
        #expect(!rejected && filter == initial)
        let accepted = try filter.revealCreated(remote, catalog: catalog, items: items, preferences: .init())
        #expect(accepted && filter.customer == customer && filter.focus == next)
        filter.customer = OmniCustomerScope(folderID: S.staleFolder)
        let stale = filter
        #expect(throws: Problem.self) {
            try filter.revealCreated(remote, catalog: catalog, items: items, preferences: .init())
        }
        #expect(filter == stale)
    }

    @Test("跟随上级的子任务定位到周视图，父任务被筛掉时不跳转")
    func followingParent() throws {
        var root = PlanItem(title: S.title, origin: .omniFocus, planned: next, tags: [S.tag], remoteID: S.parent)
        let child = PlanItem(title: S.title, origin: .omniFocus, tags: [S.tag], remoteID: S.child)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [S.parent, S.child], parents: [S.child: S.parent])
        let initial = PlanFilter(scope: .month, focus: start, source: .omniFocus, selected: [S.tag.id])
        var filter = initial
        let visible = try filter.revealCreated(child, catalog: catalog, items: [root, child], preferences: .init())
        #expect(visible && filter.focus == next && filter.scope == .week)
        #expect(filter.selected == initial.selected && filter.source == initial.source)
        let page = try PlanProjection.make(items: [root, child], preferences: .init(), filter: filter, catalog: catalog)
        #expect(page.rows == [root])
        #expect(page.days.flatMap(\.outline.rows).map(\.id) == [root.id, child.id])
        root.tags = []
        filter = initial
        let hidden = try filter.revealCreated(child, catalog: catalog, items: [root, child], preferences: .init())
        #expect(!hidden && filter == initial)
    }

    @Test("长列表预览保留新建任务和整条上级路径，高亮结束后恢复原顺序")
    func weekPreview() throws {
        let limit = PlanCalendarLayout.weekPreview
        let prefix = (0..<limit).map { PlanItem(title: S.title + String($0), planned: next) }
        let root = PlanItem(title: S.title, origin: .omniFocus, planned: next, remoteID: S.parent)
        let child = PlanItem(title: S.title, origin: .omniFocus, remoteID: S.child)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [S.parent, S.child], parents: [S.child: S.parent])
        let tree = try OmniTaskTree(catalog: catalog, items: prefix + [root, child])
        let outline = try PlanCalendarOutline(items: prefix + [root], tree: tree, context: [child.id])
        let path = outline.path(to: child.id)
        #expect(path == [root.id, child.id])
        let preview = outline.weekPreview(outline.rows, revealing: child.id)
        #expect(preview.count == limit && Set(preview.map(\.id)).count == limit)
        #expect(preview.suffix(path.count).map(\.id) == [root.id, child.id])
        #expect(outline.weekPreview(outline.rows, revealing: nil).map(\.id) == prefix.map(\.id))
    }
}
