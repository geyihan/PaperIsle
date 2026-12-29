import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("日历清单、时间轴与待排栏的父子层级")
struct CalendarListHierarchyTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let nextDay = 1
        static let clock = PlanClock(hour: 10, minute: 15)
        static let root = "group", follower = "follower", child = "action"
        static let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [root, follower, child],
                                         parents: [follower: root, child: follower])
    }

    private let monday: Date
    init() throws { monday = try WeekPolicy.decode(Sample.monday) }

    private func snapshot(_ items: [PlanItem], filter: PlanFilter, catalog: OmniCatalog? = nil,
                          timeline: Bool = true, onlyUnfinished: Bool = false,
                          breakdown: WeekPlanBreakdown? = nil, dependencies: [PlanDependency] = []) throws -> PlanCalendarSnapshot {
        let request = PlanRequest(version: UUID(), restricted: false, filter: filter,
                                  omniEnabled: catalog != nil, projectDisplay: .automatic, calendarEnabled: false,
                                  calendarRevision: UUID(), zone: .current, today: monday, timeline: timeline,
                                  backlog: .unscheduled, onlyUnfinished: onlyUnfinished, weekBreakdown: breakdown)
        return try PlanCalendarSnapshot(request: request, items: items, preferences: .init(), libraries: [:],
                                        catalog: catalog, dependencies: dependencies, calendar: .init(status: .off), now: monday)
    }

    @Test("隐藏不可用任务时时间轴同步应用依赖过滤")
    func timelineHideUnavailable() throws {
        let previous = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -Sample.nextDay, to: monday))
        let prerequisite = PlanItem(title: Sample.root)
        let overdue = PlanItem(title: Sample.follower, planned: previous)
        let urgent = PlanItem(title: Sample.child, due: monday)
        let items = [prerequisite, overdue, urgent]
        let dependencies = [
            PlanDependency(predecessorID: prerequisite.id, successorID: overdue.id),
            PlanDependency(predecessorID: prerequisite.id, successorID: urgent.id)
        ]
        let unfiltered = try snapshot(items, filter: .init(scope: .day, focus: monday), dependencies: dependencies)
        #expect(unfiltered.carryover == [overdue])
        #expect(unfiltered.urgent == [urgent])

        let hidden = try snapshot(items, filter: .init(scope: .day, focus: monday, hideUnavailable: true),
                                  dependencies: dependencies)
        #expect(hidden.carryover.isEmpty)
        #expect(hidden.urgent.isEmpty)

        let unblocked = try snapshot(items, filter: .init(scope: .day, focus: monday, hideUnavailable: true))
        #expect(unblocked.carryover == [overdue])
        #expect(unblocked.urgent == [urgent])
    }

    @Test("预览和键盘按同一父子顺序，任务数不随分组增加", arguments: [PlanScope.day, .week])
    func untimed(_ scope: PlanScope) throws {
        let parent = PlanItem(title: "C", planned: monday)
        let branch = PlanItem(title: "B", planned: monday, localParentID: parent.id)
        let leaf = PlanItem(title: "A", planned: monday, localParentID: branch.id)
        let other = PlanItem(title: "D", planned: monday)
        let items = [leaf, branch, other, parent]
        let filter = PlanFilter(scope: scope, focus: monday)
        let page = try snapshot(items, filter: filter)
        let timeline = try #require(page.timeline[monday])
        let order = [parent, branch, leaf, other]
        #expect(timeline.untimedItems == order)
        #expect(page.keyboardRows(timelineIDs: TimelineVisibleTasks.ids(timeline, limit: 2)) == [parent, branch])
        #expect(page.keyboardRows(timelineIDs: TimelineVisibleTasks.ids(timeline, limit: nil)) == order)
        #expect(page.projection.stats.total == items.count)
        let list = try snapshot(items, filter: filter, timeline: false)
        #expect(list.keyboardRows(timelineIDs: []) == order)
        #expect(page.projection.stats == list.projection.stats)
    }

    @Test("跨日父任务只作标题，子任务保留原时刻与日期")
    func datedParent() throws {
        let tuesday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.nextDay, to: monday))
        let parent = PlanItem(title: "编排", planned: monday)
        let child = PlanItem(title: "校对", planned: tuesday, localParentID: parent.id, plannedClock: Sample.clock)
        let page = try snapshot([child, parent], filter: .init(scope: .day, focus: tuesday))
        let day = try #require(page.visibleDays.first)
        #expect(day.outline.rows.map(\.id) == [child.id])
        #expect(day.outline.rows.first?.depth == .zero)
        #expect(page.hierarchy.parentTitle(of: child.id) == parent.title)
        #expect(page.hierarchy.timelineLabel(child.title, for: child.id).contains(parent.title))
        let grid = try #require(page.timeline[tuesday])
        #expect(grid.untimedItems.isEmpty)
        #expect(grid.timedBlocks.map(\.startClock) == [Sample.clock])
        #expect(page.keyboardRows(timelineIDs: [parent.id, child.id]) == [child])
    }

    @Test("继承排期的 OmniFocus 任务不占用预览名额或键盘目标")
    func inherited() throws {
        let group = PlanItem(title: "项目", origin: .omniFocus, planned: monday, remoteID: Sample.root)
        let context = PlanItem(title: "分组", origin: .omniFocus, remoteID: Sample.follower)
        let child = PlanItem(title: "执行", origin: .omniFocus, planned: monday, remoteID: Sample.child)
        let page = try snapshot([child, group, context], filter: .init(scope: .week, focus: monday), catalog: Sample.catalog)
        let grid = try #require(page.timeline[monday])
        #expect(grid.untimedItems == [group, child])
        #expect(page.hierarchy.parentTitle(of: child.id) == context.title)
        #expect(page.keyboardRows(timelineIDs: [group.id, context.id, child.id]) == [group, child])
        #expect(page.backlog.isEmpty)
        #expect(page.projection.stats.total == grid.untimedItems.count)
    }

    @Test("同名同刻的重叠块保留原有列和时长")
    func overlapping() throws {
        let group = PlanItem(title: "核对", planned: monday, plannedClock: Sample.clock)
        let child = PlanItem(title: group.title, status: .doing, planned: monday,
                             localParentID: group.id, plannedClock: Sample.clock)
        let page = try snapshot([child, group], filter: .init(scope: .day, focus: monday))
        let day = try #require(page.visibleDays.first)
        let original = DayTimelineLayout.build(date: monday, items: day.items, catalog: nil)
        let grid = try #require(page.timeline[monday])
        #expect(day.items == [child, group])
        #expect(day.outline.rows.map(\.id) == [group.id, child.id])
        #expect(grid.timedBlocks == original.timedBlocks)
    }

    @Test("待排搜索、批量候选与辅助标题分离，周概览筛选不改变待排范围")
    func backlog() throws {
        let parent = PlanItem(title: "C", planned: monday)
        let branch = PlanItem(title: "B", localParentID: parent.id)
        let leaf = PlanItem(title: "A", localParentID: branch.id)
        let page = try snapshot([leaf, parent, branch], filter: .init(scope: .week, focus: monday), breakdown: .running)
        #expect(page.visibleRows.isEmpty)
        #expect(page.backlog == [branch, leaf])
        let shown = page.matching(leaf.title)
        #expect(shown == [leaf])
        let outline = try page.backlogHierarchy.outline(for: shown)
        #expect(outline.rows.map(\.id) == [parent.id, branch.id, leaf.id])
        #expect(outline.rows.compactMap(\.title) == [parent.title, branch.title])
        #expect(outline.rows.filter { $0.title == nil }.map(\.id) == shown.map(\.id))
        #expect(page.projection.rows == [parent])
    }

    @Test("标签与依赖筛选不通过辅助标题重新显示上级")
    func scopedParents() throws {
        let tag = try PlanFacet.local("校对")
        let other = PlanItem(title: "前置任务", planned: monday)
        let parent = PlanItem(title: "分组", planned: monday)
        let child = PlanItem(title: "已排", planned: monday, tags: [tag], localParentID: parent.id)
        let queued = PlanItem(title: "待排", tags: [tag], localParentID: parent.id)
        let items = [other, parent, child, queued]
        let tagged = try snapshot(items, filter: .init(scope: .week, focus: monday, selected: [tag.id]))
        let dependency = PlanDependency(predecessorID: other.id, successorID: parent.id)
        let available = try snapshot(items, filter: .init(scope: .week, focus: monday, hideUnavailable: true),
                                     dependencies: [dependency])
        for page in [tagged, available] {
            #expect(page.hierarchy.timelineLabel(child.title, for: child.id) == child.title)
            #expect(page.backlogHierarchy.parentTitle(of: queued.id) == nil)
            #expect(page.backlog == [queued])
        }
    }

    @Test("仅未完成隐藏已完成的上级，同时保留可见的跨日家族")
    func finishedParent() throws {
        let date = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.nextDay, to: monday))
        let completed = PlanItem(title: "已完成", status: .done, planned: monday, completed: monday)
        let running = PlanItem(title: "未完成", planned: monday)
        let first = PlanItem(title: "修订", planned: date, localParentID: completed.id)
        let second = PlanItem(title: "预览", planned: date, localParentID: running.id)
        let page = try snapshot([first, second, completed, running], filter: .init(scope: .day, focus: date),
                                onlyUnfinished: true)
        #expect(page.hierarchy.parentTitle(of: first.id) == nil)
        #expect(page.hierarchy.parentTitle(of: second.id) == running.title)
        #expect(Set(page.visibleRows.map(\.id)) == [first.id, second.id])
    }
}
