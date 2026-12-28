import Foundation
import Testing
@testable import PaperIsle

@Suite("周概览时间冲突")
struct WeekConflictSummaryTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let course = "练习", job = "整理资料", note = "笔记"
        static let study = "课程", work = "工作"
        static let start = PlanClock(hour: 20, minute: .zero)
        static let hour = PlanClock.minutesPerHour, half = hour / 2
        static let middle = PlanClock(hour: start.hour, minute: half)
        static let end = PlanClock(hour: start.hour + 1, minute: .zero)
        static let pair = 2, one = 1
    }

    private typealias S = Sample
    private let monday: Date, sunday: Date, prior: Date

    init() throws {
        let start = try WeekPolicy.decode(S.monday)
        monday = start
        sunday = try #require(PlanFilter(scope: .week, focus: start).dates.last)
        prior = try #require(WeekPolicy.shift(start, by: WeekPolicy.prior))
    }

    private func page(_ items: [PlanItem], project: PlanFacet? = nil,
                      status: CalendarBusyFeed.Status = .ready, busy: [CalendarBusySpan] = [],
                      enabled: Bool = true, filterConflicts: Bool = true) throws -> PlanCalendarSnapshot {
        var filter = PlanFilter(scope: .week, focus: monday)
        if let project { filter.selected = [project.id] }
        let request = PlanRequest(version: UUID(), restricted: false, filter: filter,
                                  omniEnabled: false, projectDisplay: .automatic, calendarEnabled: enabled,
                                  calendarRevision: UUID(), zone: .current, today: monday, timeline: true,
                                  backlog: .unscheduled, weekBreakdown: filterConflicts ? .conflicts : nil)
        return try PlanCalendarSnapshot(request: request, items: items, preferences: .init(group: .project),
                                        libraries: [:], catalog: nil, dependencies: [],
                                        calendar: .init(status: status, spans: busy), now: monday)
    }

    private func meeting(_ day: Date) throws -> CalendarBusySpan {
        let start = try #require(S.middle.exactDate(on: day))
        let end = try #require(S.end.exactDate(on: day))
        return CalendarBusySpan(start: start, end: end, isAllDay: false)
    }

    @Test("每项只算一次，筛选后仍检查隐藏项目，日负荷和实耗不随筛选重算")
    func hiddenProject() throws {
        let study = try PlanFacet.local(S.study), work = try PlanFacet.local(S.work)
        var course = PlanItem(title: S.course, project: study, estimatedMinutes: S.hour * S.pair, actualMinutes: S.half)
        try course.setScheduleParts([.init(day: monday, clock: S.start, minutes: S.hour),
                                     .init(day: sunday, clock: S.start, minutes: S.hour)])
        var job = PlanItem(title: S.job, extra: true, project: work)
        try job.setScheduleParts([.init(day: monday, clock: S.middle, minutes: S.hour),
                                  .init(day: sunday, clock: S.middle, minutes: S.hour)])
        let note = PlanItem(title: S.note, planned: monday, project: study, estimatedMinutes: S.half)
        let items = [course, job, note]
        let all = try page(items)
        #expect(all.weekConflicts.count == S.pair)
        #expect(Set(all.visibleRows.map(\.id)) == [job.id, course.id])
        let before = try page(items, project: study, filterConflicts: false)
        let scoped = try page(items, project: study)
        #expect(scoped.weekConflicts.count == S.one)
        #expect(scoped.weekConflicts.first[course.id]?.source == .task)
        #expect(scoped.weekConflicts.first[course.id]?.interval.start == S.middle.exactDate(on: monday))
        #expect(scoped.visibleRows == [course])
        #expect(scoped.projection.stats == before.projection.stats)
        #expect(scoped.projection.dayCapacities == before.projection.dayCapacities)
        #expect(scoped.visibleDays.map(\.stats) == before.visibleDays.map(\.stats))
        #expect(scoped.timeline[monday]?.untimedItems.isEmpty == true)
    }

    @Test("跨周任务仅检查本周，不把首段镜像、相邻时段、已完成或仅展示日历计成冲突")
    func adjacentAndOutOfWeek() throws {
        var course = PlanItem(title: S.course, estimatedMinutes: S.hour * S.pair)
        try course.setScheduleParts([.init(day: prior, clock: S.start, minutes: S.hour),
                                     .init(day: monday, clock: S.start, minutes: S.half),
                                     .init(day: monday, clock: S.middle, minutes: S.half)])
        let earlier = PlanItem(title: S.job, planned: prior, plannedClock: S.start, estimatedMinutes: S.hour)
        let done = PlanItem(title: S.note, status: .done, planned: monday, completed: monday, plannedClock: S.start)
        let later = PlanItem(title: S.job, planned: monday, plannedClock: S.end, estimatedMinutes: S.hour)
        var display = try meeting(monday)
        display.displayOnly = true
        let allDay = CalendarBusySpan(start: display.start, end: display.end, isAllDay: true)
        let result = try page([course, earlier, done, later], busy: [display, allDay])
        #expect(result.weekConflicts.coverage == .complete)
        #expect(result.weekConflicts.count == .zero && result.visibleRows.isEmpty)
        #expect(result.projection.dayCapacities[monday]?.scheduledMinutes == S.hour * S.pair)
    }

    @Test("重叠日历合并，明细指向冲突段，部分读取只显示已知冲突")
    func knownBusy() throws {
        var course = PlanItem(title: S.course)
        try course.setScheduleParts([.init(day: monday, clock: S.start, minutes: S.hour),
                                     .init(day: sunday, clock: S.start, minutes: S.hour)])
        let span = try meeting(sunday)
        let result = try page([course], status: .partial, busy: [span, span])
        #expect(result.weekConflicts.incomplete && result.weekConflicts.count == S.one)
        let hit = try #require(result.weekConflicts.first[course.id])
        #expect(hit.source == .calendar && hit.interval.start == span.start && hit.interval.end == span.end)
        #expect(result.visibleRows == [course])
        #expect(result.projection.dayCapacities[sunday]?.meetingMinutes == S.half)
        let off = try page([course], busy: [span], enabled: false)
        #expect(off.weekConflicts.coverage == .tasksOnly && off.visibleRows.isEmpty)
    }

    @Test("日历失权或输入异常时不误报无冲突，已核实的任务碰撞仍可筛选")
    func unavailable() throws {
        let course = PlanItem(title: S.course, planned: monday, plannedClock: S.start, estimatedMinutes: S.hour)
        let job = PlanItem(title: S.job, planned: monday, plannedClock: S.middle, estimatedMinutes: S.half)
        let span = try meeting(monday)
        let denied = try page([course, job], status: .denied, busy: [span])
        #expect(denied.weekConflicts.incomplete && denied.visibleRows.count == S.pair)
        let invalid = CalendarBusySpan(start: span.end, end: span.start, isAllDay: false)
        let incomplete = try page([course], busy: [invalid])
        #expect(incomplete.weekConflicts.incomplete && incomplete.visibleRows.isEmpty)
        #expect(incomplete.calendar.status == .interrupted)
        #expect(incomplete.projection.dayCapacities[monday]?.meetingMinutes == .zero)
    }
}
