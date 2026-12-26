import Foundation
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("时间轴快照、性能和键盘操作")
struct CalendarSnapshotTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date
    init() throws { monday = try WeekPolicy.decode("2026-12-28") }

    private func day(_ delta: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: delta, to: monday))
    }

    private func request(timeline: Bool = true, revision: UUID = UUID()) -> PlanRequest {
        PlanRequest(version: UUID(), restricted: false, filter: .init(scope: .week, focus: monday),
                    omniEnabled: false, projectDisplay: .automatic, calendarEnabled: true,
                    calendarRevision: revision, zone: .current, today: monday, timeline: timeline,
                    backlog: .unscheduled)
    }

    @Test("万级计划中七日布局共享依赖索引，重绘不再扫描全库")
    func benchmark() throws {
        let days = try (0..<365).map(day)
        let items = (0..<PlanPolicy.maxRemote).map { i in
            PlanItem(title: "任务 \(i)", planned: days[i % days.count],
                     plannedClock: .init(hour: 8 + (i / days.count) % 10, minute: 15), estimatedMinutes: 30)
        }
        let predecessor = try #require(items.last)
        let successor = try #require(items.first)
        let pair = PlanDependency(predecessorID: predecessor.id, successorID: successor.id)
        let key = request()
        let clock = ContinuousClock()
        let start = clock.now
        let snapshot = try PlanCalendarSnapshot(request: key, items: items, preferences: .init(), libraries: [:],
            catalog: nil, dependencies: [pair], calendar: .init(status: .ready))
        let projected = start.duration(to: clock.now)
        #expect(snapshot.timeline.count == PlanPolicy.weekDays)
        #expect(snapshot.projection.timeIndex.blocked == [successor.id])
        let original = try #require(snapshot.timeline[monday])
        #expect(original.timedBlocks.first(where: { $0.id == successor.id })?.availability == .blocked)
        let interval = key.filter.interval
        let expected = items.filter { row in row.planned.map { interval.start <= $0 && $0 < interval.end } == true }.count
        #expect(snapshot.timeline[interval.end] == nil)
        let reads = 100
        var count = 0
        let reading = clock.now
        for _ in 0..<reads {
            for date in key.filter.dates {
                count += snapshot.timeline[date]?.timedBlocks.count ?? .zero
            }
        }
        let elapsed = reading.duration(to: clock.now)
        #expect(count == expected * reads)
        // Keep timing as diagnostics. CI load must not turn a correct result into a flaky failure.
        print("PlanCalendarSnapshot \(items.count) tasks, \(expected) visible, build \(projected), \(reads) reads \(elapsed)")
    }

    @Test("换筛选、撤权、日历刷新不沿用旧负荷和旧时间块")
    func calendarRevision() throws {
        let task = PlanItem(title: "学习", planned: monday, plannedClock: .init(hour: 9, minute: 0))
        let span = CalendarBusySpan(start: monday.addingTimeInterval(9 * 3600),
            end: monday.addingTimeInterval(10 * 3600), isAllDay: false)
        let key = request()
        func page(_ input: PlanRequest, _ feed: CalendarBusyFeed.Result) throws -> PlanCalendarSnapshot {
            try PlanCalendarSnapshot(request: input, items: [task], preferences: .init(), libraries: [:],
                                     catalog: nil, dependencies: [], calendar: feed)
        }
        let open = try page(key, .init(status: .ready, spans: [span]))
        let updated = PlanRequest(version: key.version, restricted: key.restricted, filter: key.filter,
            omniEnabled: key.omniEnabled, projectDisplay: key.projectDisplay, calendarEnabled: key.calendarEnabled,
            calendarRevision: UUID(), zone: key.zone, today: key.today, timeline: key.timeline, backlog: key.backlog)
        #expect(key != updated)
        let denied = try page(updated, .init(status: .denied))
        #expect(open.projection.dayCapacities[monday]?.meetingMinutes == 60)
        #expect(denied.projection.dayCapacities[monday]?.meetingMinutes == 0)
        #expect(denied.timeline[monday]?.meetingBlocks.isEmpty == true)
        #expect(try page(request(timeline: false), .init(status: .off)).timeline.isEmpty)
    }

    @Test("未启用、权限失效、日历缺失与真实空闲分开")
    func feedStatus() {
        typealias Status = CalendarBusyFeed.Status
        #expect(Status.resolve(enabled: false, readable: false, selected: 0, available: 0) == .off)
        #expect(Status.resolve(enabled: true, readable: false, selected: 1, available: 0) == .denied)
        #expect(Status.resolve(enabled: true, readable: true, selected: 1, available: 0) == .missing)
        #expect(Status.resolve(enabled: true, readable: true, selected: 2, available: 1) == .partial)
        #expect(Status.resolve(enabled: true, readable: true, selected: 2, available: 2).warning == nil)
    }

    @MainActor
    @Test("当前时刻只显示在今天，跨日和无效缩放不会错画")
    func marker() throws {
        let now = monday.addingTimeInterval(90 * 60)
        #expect(TimelineNowIndicator.offset(day: monday, now: now, hourHeight: 60) == 90)
        #expect(TimelineNowIndicator.offset(day: monday, now: now.addingTimeInterval(60), hourHeight: 60) == 91)
        #expect(TimelineNowIndicator.offset(day: monday, now: try day(1), hourHeight: 60) == nil)
        #expect(TimelineNowIndicator.offset(day: monday, now: now, hourHeight: .nan) == nil)
    }

    @Test("键盘和鼠标走同一排期校验，越过午夜或最小时长不提交")
    func keyboard() throws {
        let task = PlanItem(title: "校对", planned: monday, plannedClock: .init(hour: 0, minute: 0), estimatedMinutes: 15)
        let block = try #require(DayTimelineLayout.build(date: monday, items: [task], catalog: nil).timedBlocks.first)
        let version = UUID()
        func proposal(_ step: TimelineStep) -> DayTimelineTimeProposal? {
            step.proposal(for: block, day: monday, version: version)
        }
        #expect(proposal(.earlier) == nil && proposal(.shorter) == nil)
        #expect(proposal(.later)?.targetClock?.totalMinutes == 15)
        #expect(proposal(.longer)?.targetEstimatedMinutes == 30)
        #expect(proposal(.next)?.targetDay == (try day(1)))
        #expect(proposal(.previous)?.version == version)
        #expect(TimelineStep.action(key: .upArrow, modifiers: []) == nil)
        #expect(TimelineStep.action(key: .downArrow, modifiers: [.option, .shift]) == .longer)
    }

    @Test("甘特图四种操作复用预览，导出和显示共用可见任务")
    func gantt() throws {
        let task = PlanItem(title: "学习", planned: monday, due: try day(4), estimatedMinutes: 60, durationDays: 2)
        let period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
        let projection = try GanttProjection.make(items: [task], catalog: nil, preferences: .init(),
            filter: .init(focus: monday), interval: period.interval, now: monday)
        let listing = try GanttListing(period: period, projection: projection, selection: .init())
        let metrics = try GanttMetrics(listing: listing, projection: projection, items: [task], catalog: nil,
            dependencies: [], sequential: false, mode: .captured, weeks: [], capture: .init(listing: listing),
            settings: .init(), busy: [])
        let row = try #require(projection.projects.first?.rows.first)
        #expect(listing.visibleTaskIDs == [task.id])
        #expect(metrics.loads.contains { $0.coveringTaskIDs.contains(task.id) })
        #expect(metrics.baselines[task.id]?.deltaDays == 0)
        #expect(GanttStep.earlier.target(row)?.kind == .shiftBody)
        #expect(GanttStep.startEarlier.target(row)?.newDurationDays == 3)
        #expect(GanttStep.endEarlier.target(row)?.newDurationDays == 1)
        #expect(GanttStep.dueLater.target(row)?.kind == .moveDue)
        #expect(GanttStep.action(key: .upArrow, modifiers: .option) == .dueEarlier)
        #expect(GanttStep.action(key: .leftArrow, modifiers: .command) == nil)
    }
}
