import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("早规划、当日收尾和下周排期的任务层级")
struct RoutineListHierarchyTests {
    private enum Sample {
        static let parent = "交付准备", child = "核对清单", suggestion = "发送清单"
        static let prerequisite = "等待资料", group = "交付"
        static let remoteParent = "parent", remoteChild = "child"
        static let reason = "改期"
    }

    private let week: DateInterval

    init() throws {
        week = try #require(PlanPolicy.calendar.dateInterval(of: .weekOfYear, for: ActionFixture.now))
    }

    @Test("遗留任务显示真实父行，另一步的建议仅补标题，标签筛选不带出父标题")
    func morning() throws {
        let previous = try #require(WeekPolicy.shift(week.start, by: WeekPolicy.prior))
        let parent = PlanItem(title: Sample.parent, planned: previous)
        let child = PlanItem(title: Sample.child, planned: previous, tags: [ActionFixture.wait],
                             localParentID: parent.id)
        let suggestion = PlanItem(title: Sample.suggestion, due: week.start, tags: [ActionFixture.wait],
                                  localParentID: parent.id)
        func morning(_ tags: Set<String>) throws -> DayRoutineModel.MorningSnapshot {
            try DayRoutineModel.morning(in: [child, suggestion, parent], today: week.start, catalog: nil,
                preferences: .init(), filter: .init(scope: .day, focus: week.start, selected: tags),
                includeHierarchy: true)
        }
        let data = try morning([])
        let carryover = try data.hierarchy.outline(for: data.carryover)
        #expect(carryover.rows.map(\.id) == [parent.id, child.id])
        #expect(carryover.rows.compactMap(\.title).isEmpty)
        #expect(carryover.ancestors(of: child.id) == [parent.id])
        let suggested = try data.hierarchy.outline(for: data.suggestions.map(\.item))
        #expect(suggested.rows.compactMap(\.title) == [parent.title])
        #expect(data.suggestions.map(\.item) == [suggestion])
        #expect(data.existing.isEmpty)
        let raw = try DayRoutineModel.morning(in: [child, suggestion, parent], today: week.start,
            catalog: nil, preferences: .init(), filter: .init(scope: .day, focus: week.start))
        #expect(raw.hierarchy.isEmpty)
        #expect(raw.carryover == data.carryover && raw.suggestions == data.suggestions)

        let filtered = try morning([ActionFixture.wait.id])
        #expect(filtered.carryover == [child])
        #expect(filtered.suggestions.map(\.item) == [suggestion])
        #expect(filtered.hierarchy.isEmpty)

        let prerequisite = PlanItem(title: Sample.prerequisite)
        let scheduled = PlanItem(title: Sample.group, planned: week.start)
        let blocked = [
            PlanDependency(predecessorID: prerequisite.id, successorID: parent.id),
            PlanDependency(predecessorID: prerequisite.id, successorID: suggestion.id),
            PlanDependency(predecessorID: prerequisite.id, successorID: scheduled.id)
        ]
        let hiddenItems = [prerequisite, child, parent, suggestion, scheduled]
        let hiddenFilter = PlanFilter(scope: .day, focus: week.start, hideUnavailable: true)
        let hidden = try DayRoutineModel.morning(in: hiddenItems, today: week.start,
            catalog: nil, preferences: .init(), filter: hiddenFilter,
            includeHierarchy: true, dependencies: blocked)
        #expect(hidden.hierarchy.parentTitle(of: child.id) == nil)
        #expect(hidden.carryover == [child])
        #expect(hidden.suggestions.isEmpty)
        #expect(hidden.existing == [scheduled])
        let hiddenFlat = try DayRoutineModel.morning(in: hiddenItems, today: week.start,
            catalog: nil, preferences: .init(), filter: hiddenFilter, dependencies: blocked)
        #expect(hiddenFlat.hierarchy.isEmpty)
        #expect(hiddenFlat.carryover == hidden.carryover)
        #expect(hiddenFlat.suggestions == hidden.suggestions)
        #expect(hiddenFlat.existing == hidden.existing)
    }

    @Test("收尾跨日父标题不计入日报和可移任务，隐藏不可用时不泄露被阻塞的父标题")
    @MainActor func evening() throws {
        let prerequisite = PlanItem(title: Sample.prerequisite)
        let parent = PlanItem(title: Sample.parent, planned: week.end)
        let child = PlanItem(title: Sample.child, planned: week.start, localParentID: parent.id)
        let remote = ActionFixture.item(Sample.remoteParent)
        let items = try DayEveningSheet.personalItems([prerequisite, parent, child, remote], catalog: nil)
        #expect(!items.contains(remote))
        let edge = PlanDependency(predecessorID: prerequisite.id, successorID: parent.id)
        let day = week.start
        var filter = PlanFilter(scope: .day, focus: day)
        let data = try DayRoutineModel.eveningList(in: items, today: day, catalog: nil,
            preferences: .init(), filter: filter, dependencies: [edge], now: day)
        let outline = try data.hierarchy.outline(for: data.summary.remainingToday)
        #expect(outline.rows.compactMap(\.title) == [parent.title])
        #expect(data.summary.movable == [child])
        #expect(data.summary.plan.total == data.summary.movable.count)
        let report = try DayRoutineModel.eveningSummary(in: items, today: day, catalog: nil,
            preferences: .init(), filter: filter, dependencies: [edge], now: day)
        #expect(report == data.summary)
        #expect(try !report.personalReport().markdown.contains(parent.title))

        filter.hideUnavailable = true
        let filtered = try DayRoutineModel.eveningList(in: items, today: day, catalog: nil,
            preferences: .init(), filter: filter, dependencies: [edge], now: day)
        #expect(filtered.summary.remainingToday == [child])
        #expect(filtered.hierarchy.isEmpty)
    }

    @Test("移到下周后按目标日期补齐祖先，未排期祖先不可选也不可移动")
    func scheduling() throws {
        let group = PlanItem(title: Sample.group)
        let parent = PlanItem(title: Sample.parent, planned: week.start, localParentID: group.id)
        let child = PlanItem(title: Sample.child, planned: week.start, localParentID: parent.id)
        let board = try WeekSchedule(items: [child, parent, group], start: week.start, includeHierarchy: true)
        let initial = try board.preview(.init())
        #expect(initial.selectable == [child.id, parent.id])
        let waiting = try board.hierarchy.outline(for: initial.waiting.map(\.item))
        #expect(waiting.rows.map(\.id) == [group.id, parent.id, child.id])
        #expect(waiting.rows.compactMap(\.title) == [group.title])
        #expect(throws: Problem.self) { try board.assigning([group.id], to: week.end, draft: .init()) }

        let draft = try board.assigning([child.id], to: week.end, draft: .init(selected: initial.selectable))
        let page = try board.preview(draft)
        #expect(draft.selected == [parent.id])
        #expect(page.waiting.map(\.item) == [parent])
        #expect(page.changed.map(\.item) == [child])
        #expect(page.conflicts.isEmpty)
        let target = try #require(page.byDay[week.end])
        let scheduled = try board.hierarchy.outline(for: target.map(\.item))
        #expect(scheduled.rows.compactMap(\.title) == [group.title, parent.title])
        #expect(scheduled.rows.last?.id == child.id)
        #expect(target.map(\.day) == [week.start])

        let later = try #require(board.days.last)
        var final = try board.assigning(draft.selected, to: later, draft: draft)
        final.editReason(Sample.reason)
        let changed = try board.preview(final)
        #expect(changed.changed.map(\.item) == [child, parent])
        let earlierRows = try #require(changed.changedByDay[week.end])
        let earlier = try board.hierarchy.outline(for: earlierRows.map(\.item))
        #expect(earlier.rows.compactMap(\.title) == [group.title, parent.title])
        #expect(changed.changedByDay[later]?.map(\.item) == [parent])
        let validator = try WeekSchedule(items: [child, parent, group], start: week.start)
        #expect(validator.hierarchy.isEmpty)
        try validator.apply(&final) { changes, reason in
            #expect(changes == [child.id: week.end, parent.id: later])
            #expect(reason == Sample.reason)
        }
        #expect(!final.dirty)
    }

    @Test("关闭扩展时排期约束目录不得提供父标题，排除项目后也不保留关联")
    func scheduleCatalog() throws {
        let parent = ActionFixture.item(Sample.remoteParent)
        var child = ActionFixture.item(Sample.remoteChild)
        child.planned = week.start
        let items = [child, parent]
        let catalog = ActionFixture.catalog(items, parents: [Sample.remoteChild: Sample.remoteParent])
        let live = try WeekSchedule(items: items, start: week.start, catalog: catalog, includeHierarchy: true)
        #expect(live.hierarchy.parentTitle(of: child.id) == parent.title)
        let offline = try WeekSchedule(items: items, start: week.start, constraintCatalog: catalog,
                                       includeHierarchy: true)
        #expect(offline.hierarchy.isEmpty)
        #expect(try offline.preview(.init()).selectable == [child.id])
        let excluded = try WeekSchedule(items: items, start: week.start,
            workScope: .init(excludedProjects: [ActionFixture.facet.id]), catalog: catalog, includeHierarchy: true)
        #expect(excluded.hierarchy.isEmpty)
        #expect(try excluded.preview(.init()).waiting.isEmpty)
    }
}
