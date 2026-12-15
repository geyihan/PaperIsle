import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("失联任务与当前计划的隔离")
struct PlanMissingTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let active = "active", retained = "retained", cancelled = "cancelled", child = "child"
        static let project = PlanFacet(id: "formerProject", path: ["旧项目"])
        static let root = PlanFacet(id: "reading", path: ["阅读"])
        static let unused = PlanFacet(id: "unused", path: ["当前未使用"])
        static let nested = PlanFacet(id: "formerTag", path: root.path + ["旧标签"])
    }
    private typealias S = Sample

    @Test("各时间范围、复盘及取消任务开关都不显示或计算失联副本", arguments: PlanScope.allCases)
    func visibleTasks(_ scope: PlanScope) throws {
        let date = try WeekPolicy.decode(S.monday)
        let planned = scope == .unscheduled ? nil : date
        let current = PlanItem(title: S.active, origin: .omniFocus, planned: planned, remoteID: S.active)
        let old = PlanItem(title: S.retained, origin: .omniFocus, status: .done, planned: planned,
                           original: date, completed: date, remoteID: S.retained, missing: true)
        let dropped = PlanItem(title: S.cancelled, origin: .omniFocus, status: .cancelled, planned: planned,
                               remoteID: S.cancelled, missing: true)
        for show in [false, true] {
            let filter = PlanFilter(scope: scope, focus: date, source: show ? .omniFocus : nil,
                                    reviewDay: scope == .review && show, showCancelled: show)
            let page = try PlanProjection.make(items: [old, current, dropped], preferences: .init(), filter: filter)
            #expect(page.rows == [current] && page.count == 1)
            #expect(page.days.flatMap(\.outline.rows).map(\.item) == [current])
            #expect(page.stats == PlanStats([current]) && page.hiddenCancelled == .zero)
            #expect(page.buckets.map(\.count) == [1])
        }
    }

    @Test("仅失联任务使用的分组不再出现，旧筛选保持收窄，恢复同步后按原筛选命中", arguments: PlanGroup.allCases)
    func grouping(_ group: PlanGroup) throws {
        let date = try WeekPolicy.decode(S.monday)
        let key = EntryKey(library: UUID(), document: UUID())
        var old = PlanItem(title: S.retained, origin: .omniFocus, planned: date, key: key, libraryName: "旧知识库",
                           project: S.project, tags: [S.nested], remoteID: S.retained, missing: true)
        let current = PlanItem(title: S.active, origin: .omniFocus, planned: date, remoteID: S.active)
        let id = switch group {
        case .project: S.project.id
        case .tag: S.nested.id
        case .library: key.library.uuidString
        }
        let preferences = PlanPreferences(group: group, hideEmpty: false)
        var filter = PlanFilter(focus: date, source: .omniFocus)
        let page = try PlanProjection.make(items: [old, current], preferences: preferences, filter: filter)
        #expect(page.chooserBuckets.map(\.id) == [PlanProjection.unassigned])
        #expect(page.buckets.map(\.id) == [PlanProjection.unassigned])
        #expect(page.tree.tags.isEmpty && page.tree.branches.isEmpty)

        filter.selected = [id]
        let restricted = try PlanProjection.make(items: [old, current], preferences: preferences, filter: filter)
        #expect(restricted.selected == [id] && restricted.rows.isEmpty)
        let placeholder = try #require(restricted.buckets.first { $0.id == id })
        #expect(placeholder.count == .zero && placeholder.label == group.unavailable)
        #expect(placeholder.path == group.unavailable && placeholder.pathHint == nil)

        old.missing = false
        let recovered = try PlanProjection.make(items: [old, current], preferences: preferences, filter: filter)
        #expect(recovered.rows == [old])
    }

    @Test("失联子标签不改变日历和甘特图的折叠筛选，当前目录空标签仍可选")
    func collapsedTag() throws {
        let date = try WeekPolicy.decode(S.monday)
        let current = PlanItem(title: S.active, origin: .omniFocus, planned: date, tags: [S.root], remoteID: S.active)
        let old = PlanItem(title: S.retained, origin: .omniFocus, planned: date, tags: [S.nested],
                           remoteID: S.retained, missing: true)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [S.active], parents: [:],
                                  tags: [S.root, S.unused], plannedDates: [:], displayOnly: [])
        let branch = PlanTagTree.treePrefix + (try PlanFacet.local(S.root.name)).id
        let preferences = PlanPreferences(group: .tag, collapsed: [branch])
        let filter = PlanFilter(focus: date, source: .omniFocus, selected: [S.root.id])
        let page = try PlanProjection.make(items: [current, old], preferences: preferences, filter: filter, catalog: catalog)
        #expect(page.rows == [current] && page.tree.branches.isEmpty)
        #expect(page.chooserBuckets.map(\.id) == [S.root.id, S.unused.id])
        let gantt = try GanttProjection.make(items: [current, old], catalog: catalog, preferences: preferences,
                                            filter: filter, interval: filter.interval, now: date)
        #expect(gantt.projects.flatMap(\.rows).map(\.item) == [current])
    }

    @Test("保留正常子任务跟随排期，拒绝目录引用失联父任务")
    func descendants() throws {
        let date = try WeekPolicy.decode(S.monday)
        let parent = PlanItem(title: S.active, origin: .omniFocus, planned: date, remoteID: S.active)
        let child = PlanItem(title: S.child, origin: .omniFocus, remoteID: S.child)
        let old = PlanItem(title: S.retained, origin: .omniFocus, planned: date, remoteID: S.retained, missing: true)
        func page(_ scope: PlanScope, under id: String) throws -> PlanProjection {
            let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [S.active, S.child], parents: [S.child: id])
            return try PlanProjection.make(items: [old, child, parent], preferences: .init(),
                                           filter: .init(scope: scope, focus: date), catalog: catalog)
        }
        let week = try page(.week, under: S.active)
        #expect(week.rows == [parent] && week.count == 1)
        #expect(week.days.flatMap(\.outline.rows).map(\.item) == [parent, child])
        #expect(try page(.unscheduled, under: S.active).rows.isEmpty)
        #expect(throws: Problem.self) { try page(.week, under: S.retained) }
    }
}
