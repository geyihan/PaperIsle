import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划日历的未完成筛选和系统日历开关")
struct UnfinishedCalendarTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let clock = PlanClock(hour: 9, minute: 0)
        static let meetingMinutes = 60
        static let parent = "parent", child = "child", done = "done"
    }

    private let monday: Date
    private let meeting: CalendarBusySpan
    init() throws {
        let date = try WeekPolicy.decode(Sample.monday)
        let start = try #require(PlanPolicy.calendar.date(byAdding: .minute, value: Sample.clock.totalMinutes, to: date))
        let end = try #require(PlanPolicy.calendar.date(byAdding: .minute, value: Sample.meetingMinutes, to: start))
        monday = date
        meeting = CalendarBusySpan(start: start, end: end, isAllDay: false)
    }

    private func request(_ filter: PlanFilter, calendarEnabled: Bool = true, timeline: Bool = true) -> PlanRequest {
        PlanRequest(version: UUID(), restricted: false, filter: filter, omniEnabled: false,
                    projectDisplay: .automatic, calendarEnabled: calendarEnabled, calendarRevision: UUID(),
                    zone: .current, today: monday, timeline: timeline, backlog: .unscheduled)
    }

    private func page(_ request: PlanRequest, _ items: [PlanItem], preferences: PlanPreferences = .init(),
                      catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [],
                      status: CalendarBusyFeed.Status = .ready) throws -> PlanCalendarSnapshot {
        try PlanCalendarSnapshot(request: request, items: items, preferences: preferences, libraries: [:],
                                 catalog: catalog, dependencies: dependencies, calendar: .init(status: status, spans: [meeting]))
    }

    @Test("筛选不改变原有统计、日期、容量、每周重点和忙碌时间", arguments: [PlanScope.day, .week, .month, .unscheduled])
    func display(_ scope: PlanScope) throws {
        let filter = PlanFilter(scope: scope, focus: monday, showCancelled: true)
        let date = scope == .unscheduled ? nil : monday
        let clock = date == nil ? nil : Sample.clock
        let todo = PlanItem(title: "准备", planned: date, plannedClock: clock)
        let extra = PlanItem(title: "临时任务", status: .doing, planned: date, extra: true)
        let done = PlanItem(title: "完成", status: .done, planned: date, completed: monday, plannedClock: clock)
        let cancelled = PlanItem(title: "取消", status: .cancelled, planned: date)
        let missing = PlanItem(title: "失联", origin: .omniFocus, planned: date, remoteID: "missing", missing: true)
        let outside = PlanItem(title: "范围外", planned: scope == .unscheduled ? monday : filter.interval.end)
        let items = [todo, extra, done, cancelled, missing, outside]
        let preferences = PlanPreferences(weeklyFocus: [Sample.monday: [done.id, todo.id]])
        let original = request(filter)
        var active = original
        active.onlyUnfinished = true
        #expect(original != active)
        let all = try page(original, items, preferences: preferences)
        let filtered = try page(active, items, preferences: preferences)
        #expect(all.unfinishedCount == 2 && filtered.unfinishedCount == 2)
        #expect(all.visibleDays.flatMap(\.items) == all.projection.rows)
        #expect(Set(all.projection.rows.map(\.id)) == [todo.id, extra.id, done.id, cancelled.id])
        #expect(filtered.visibleDays.map(\.date) == filter.dates)
        #expect(filtered.visibleDays.flatMap(\.items) == [todo, extra])
        #expect(filtered.visibleDays.flatMap(\.outline.rows).map(\.id) == [todo.id, extra.id])
        #expect(filtered.visibleDays.map(\.stats) == all.projection.days.map(\.stats))
        #expect(filtered.projection.rows == all.projection.rows)
        #expect(filtered.projection.stats == all.projection.stats)
        #expect(filtered.projection.dayCapacities == all.projection.dayCapacities)
        if scope == .week { #expect(filtered.focus == [done, todo]) }
        if scope == .week || scope == .day {
            let timeline = try #require(filtered.timeline[monday])
            #expect(timeline.timedBlocks.map(\.id) == [todo.id])
            #expect(timeline.untimedItems == [extra])
            #expect(timeline.meetingBlocks.count == 1)
            #expect(timeline.meetingBlocks == all.timeline[monday]?.meetingBlocks)
            #expect(timeline.timedBlocks.first?.overlappingMeetings.count == 1)
        } else {
            #expect(filtered.timeline.isEmpty)
        }
    }

    @Test("周概览只切换任务列、时间网格与键盘目标，整周统计、日负荷和日历占用保持不变")
    func breakdown() throws {
        let study = PlanItem(title: "练习", status: .doing, planned: monday, plannedClock: Sample.clock)
        let todo = PlanItem(title: "阅读", planned: monday)
        let finished = PlanItem(title: "整理", status: .done, planned: monday, completed: monday)
        let items = [study, todo, finished]
        let original = request(.init(scope: .week, focus: monday))
        let all = try page(original, items)
        var active = original
        active.weekBreakdown = .running
        #expect(original != active)
        let running = try page(active, items)
        #expect(running.visibleRows == [study])
        #expect(running.keyboardRows(timelineIDs: Set(items.map(\.id))) == [study])
        #expect(running.visibleDays.flatMap(\.outline.rows).map(\.id) == [study.id])
        #expect(running.visibleDays.map(\.stats) == all.visibleDays.map(\.stats))
        #expect(running.projection.stats == all.projection.stats)
        #expect(running.projection.dayCapacities == all.projection.dayCapacities)
        #expect(running.unfinishedCount == all.unfinishedCount)
        #expect(running.timeline[monday]?.meetingBlocks == all.timeline[monday]?.meetingBlocks)
        active.weekBreakdown = .extra
        let none = try page(active, items)
        #expect(none.visibleRows.isEmpty && none.visibleDays.count == PlanPolicy.weekDays)
        active.onlyUnfinished = true
        #expect(active.activeBreakdown == nil)
        #expect(try Set(page(active, items).visibleRows.map(\.id)) == [study.id, todo.id])
        active = request(.init(scope: .day, focus: monday))
        active.weekBreakdown = .extra
        #expect(active.activeBreakdown == nil)
        #expect(try page(active, items).visibleRows.count == items.count)
    }

    @Test("合并时间冲突只查目标时段，关闭日历不查询，过期请求直接停止")
    func proposalValidation() throws {
        let task = PlanItem(title: "练习")
        let overlap = PlanItem(title: "阅读", planned: monday, plannedClock: Sample.clock)
        let items = [task, overlap]
        var input = request(.init(scope: .week, focus: monday))
        let proposal = DayTimelineTimeProposal(item: task, targetDay: monday, targetClock: Sample.clock,
                                               targetEstimatedMinutes: Sample.meetingMinutes, version: input.version)
        func check(_ input: PlanRequest, queries: inout [DateInterval]) throws -> String? {
            try PlannerTimeCheck(proposal: proposal, request: input)
                .notice(items: items, preferences: .init(), catalog: nil, dependencies: []) { range in
                    queries.append(range)
                    return .init(status: .ready, spans: [meeting])
                }
        }
        var reviewer = PlannerTimeCheck(proposal: proposal, request: input)
        func review(_ spans: [CalendarBusySpan]) throws -> PlannerTimeCheck.Result {
            try reviewer.evaluate(items: items, preferences: .init(), catalog: nil, dependencies: []) { _ in
                .init(status: .ready, spans: spans)
            }
        }
        let reviewed = try review([meeting])
        let accepted = try #require(reviewed.partConflicts)
        reviewer.accepted = accepted
        #expect(try review([meeting, meeting]).notice == nil)
        let middle = meeting.start.addingTimeInterval(meeting.end.timeIntervalSince(meeting.start) / 2)
        let shorter = CalendarBusySpan(start: meeting.start, end: middle, isAllDay: false)
        #expect(try review([shorter]).notice != nil)
        var queries = [DateInterval]()
        let combined = try #require(check(input, queries: &queries))
        #expect(queries == [DateInterval(start: meeting.start, end: meeting.end)])
        #expect(combined.contains(MeetingSchedule.warning) && !combined.contains(overlap.title))
        input = request(input.filter, calendarEnabled: false)
        #expect(throws: (any Error).self) { _ = try check(input, queries: &queries) }
        #expect(queries.count == 1)
        let offline = PlanRequest(version: proposal.version, restricted: false, filter: input.filter, omniEnabled: false,
                                  projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(),
                                  zone: .current, today: monday, timeline: true, backlog: .unscheduled)
        let tasksOnly = try #require(check(offline, queries: &queries))
        #expect(queries.count == 1 && combined.contains(tasksOnly) && !tasksOnly.contains(MeetingSchedule.warning))
    }

    @Test("旧请求带有未完成筛选时复盘仍保留完成和取消项")
    func review() throws {
        let items = [PlanItem(title: "原计划", planned: monday),
                     PlanItem(title: "完成", status: .done, planned: monday, completed: monday),
                     PlanItem(title: "取消", status: .cancelled, planned: monday)]
        var active = request(.init(scope: .review, focus: monday))
        active.onlyUnfinished = true
        let review = try page(active, items)
        #expect(review.visibleDays.flatMap(\.items) == items)
        #expect(review.unfinishedCount == .zero)
    }

    @Test("仅统计工作范围、来源、标签和可用性筛选后保留的任务")
    func scopeAndAvailability() throws {
        let tag = try PlanFacet.local("核对")
        let excluded = try PlanFacet.local("忽略")
        let preferences = PlanPreferences(workRules: .init(excludedProjects: [excluded.id]))
        let item = PlanItem(title: "任务", planned: monday, tags: [tag])
        let blocked = PlanItem(title: "依赖", planned: monday, tags: [tag])
        let pair = PlanDependency(predecessorID: item.id, successorID: blocked.id)
        let items = [item, blocked, PlanItem(title: "无标签", planned: monday),
                     PlanItem(title: "排除", planned: monday, project: excluded, tags: [tag]),
                     PlanItem(title: "其他来源", origin: .omniFocus, planned: monday, tags: [tag], remoteID: "other")]
        var active = request(.init(scope: .day, focus: monday, source: .local, selected: [tag.id], hideUnavailable: true))
        active.onlyUnfinished = true
        let snapshot = try page(active, items, preferences: preferences, dependencies: [pair])
        #expect(snapshot.unfinishedCount == 1)
        #expect(snapshot.visibleDays.flatMap(\.items) == [item])
        #expect(snapshot.projection.hiddenUnavailable == 1)
    }

    @Test("已完成的中间层不遮住独立排期的子任务，折叠仅作用于保留的父子链")
    func localHierarchy() throws {
        let root = PlanItem(title: "父任务", planned: monday)
        let done = PlanItem(title: "完成", status: .done, planned: monday, completed: monday, localParentID: root.id)
        let child = PlanItem(title: "子任务", planned: monday, localParentID: done.id)
        let nested = PlanItem(title: "明细", planned: monday, localParentID: child.id)
        var active = request(.init(scope: .day, focus: monday))
        active.onlyUnfinished = true
        let snapshot = try page(active, [root, done, child, nested])
        let outline = try #require(snapshot.visibleDays.first?.outline)
        #expect(snapshot.unfinishedCount == 3)
        #expect(outline.rows.map(\.id) == [root.id, child.id, nested.id])
        #expect(outline.rows.map(\.depth) == [0, 1, 2])
        #expect(outline.rows.map(\.childCount) == [1, 1, 0])
        #expect(outline.visible(collapsed: [child.id]).map(\.id) == [root.id, child.id])
        let hiddenRoot = PlanItem(title: "完成的父任务", status: .done, planned: monday, completed: monday)
        let independent = PlanItem(title: "单独排期", planned: monday, localParentID: hiddenRoot.id)
        let reduced = try page(active, [hiddenRoot, independent])
        let rows = reduced.visibleDays.flatMap(\.outline.rows)
        #expect(rows.map(\.id) == [independent.id])
        #expect(rows.first?.depth == .zero)
    }

    @Test("继承排期的子项只作上下文，完成的子项移除，独立任务不重复计算")
    func inheritedContext() throws {
        let parent = PlanItem(title: "父任务", origin: .omniFocus, planned: monday, remoteID: Sample.parent)
        let child = PlanItem(title: "子任务", origin: .omniFocus, remoteID: Sample.child)
        let done = PlanItem(title: "完成", origin: .omniFocus, status: .done, completed: monday, remoteID: Sample.done)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Sample.parent, Sample.child, Sample.done],
                                  parents: [Sample.child: Sample.parent, Sample.done: Sample.parent])
        var active = request(.init(scope: .week, focus: monday))
        active.onlyUnfinished = true
        let snapshot = try page(active, [parent, child, done], catalog: catalog)
        let rows = snapshot.visibleDays.flatMap(\.outline.rows)
        #expect(rows.map(\.id) == [parent.id, child.id])
        #expect(rows.map(\.isContext) == [false, true])
        #expect(rows.map(\.childCount) == [1, 0])
        #expect(rows.last?.schedule?.day == monday)
        #expect(snapshot.unfinishedCount == 1)
        #expect(snapshot.timeline[monday]?.untimedItems == [parent])
        #expect(snapshot.backlog.isEmpty)
    }

    @Test("即使没有未完成任务，仍按开关和读取状态决定是否展示及扣除忙碌时段",
          arguments: [CalendarBusyFeed.Status.ready, .partial, .denied, .missing, .interrupted, .off])
    func staleCalendarInput(_ status: CalendarBusyFeed.Status) throws {
        let done = PlanItem(title: "完成", status: .done, planned: monday, completed: monday)
        for enabled in [true, false] {
            var active = request(.init(scope: .week, focus: monday), calendarEnabled: enabled)
            active.onlyUnfinished = true
            let snapshot = try page(active, [done], status: status)
            let readable = enabled && (status == .ready || status == .partial)
            #expect(snapshot.calendar.status == (enabled ? status : .off))
            #expect(snapshot.calendar.spans == (readable ? [meeting] : []))
            #expect(snapshot.projection.dayCapacities[monday]?.meetingMinutes == (readable ? Sample.meetingMinutes : .zero))
            #expect(snapshot.unfinishedCount == .zero)
            #expect(snapshot.visibleDays.flatMap(\.items).isEmpty)
            #expect(snapshot.timeline[monday]?.meetingBlocks.count == (readable ? 1 : .zero))
        }
    }

    @Test("只有存在行内输入框的日期和清单使用行内新建")
    func creationRoute() {
        for scope in [PlanScope.day, .week] {
            let filter = PlanFilter(scope: scope, focus: monday)
            #expect(request(filter).requiresDetailedCreation(on: monday))
            let list = request(filter, timeline: false)
            #expect(!list.requiresDetailedCreation(on: monday))
            if scope == .week { #expect(list.requiresDetailedCreation(on: nil)) }
        }
        let backlog = request(.init(scope: .unscheduled, focus: monday), timeline: false)
        #expect(!backlog.requiresDetailedCreation(on: nil))
    }

    @Test("键盘只选当前展开的任务，排除周末、收起项和已完成项")
    func keyboardTargets() throws {
        let saturday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 5, to: monday))
        let timed = PlanItem(title: "本地时段", planned: monday, plannedClock: Sample.clock)
        let first = PlanItem(title: "上午", planned: monday)
        let other = PlanItem(title: "下午", planned: monday)
        let weekend = PlanItem(title: "周末", planned: saturday)
        let done = PlanItem(title: "完成", status: .done, planned: monday, completed: monday)
        var input = request(.init(scope: .week, focus: monday))
        input.onlyUnfinished = true
        let result = try page(input, [timed, first, other, weekend, done])
        let data = try #require(result.timeline[monday])
        let shown = TimelineVisibleTasks.ids(data, limit: 1)
        let untimed = try #require(data.untimedItems.first)
        #expect(Set(result.keyboardRows(timelineIDs: shown).map(\.id)) == [timed.id, untimed.id])
        let expanded = TimelineVisibleTasks.ids(data, limit: nil)
        #expect(result.keyboardRows(timelineIDs: expanded).count == 3)
        let week = expanded.union(TimelineVisibleTasks.ids(result.timeline[saturday], limit: nil))
        #expect(result.keyboardRows(timelineIDs: week).count == 4)
        #expect(result.keyboardRows(timelineIDs: []).isEmpty)
    }
}
