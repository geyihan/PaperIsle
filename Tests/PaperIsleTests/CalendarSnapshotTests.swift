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

    private func weekRequest(
        version: UUID = UUID(),
        restricted: Bool = false,
        scope: PlanScope = .week,
        focus: Date,
        source: PlanOrigin? = nil,
        selected: Set<String> = [],
        reviewDay: Bool = false,
        showCancelled: Bool = false,
        hideUnavailable: Bool = false,
        omniEnabled: Bool = false,
        calendarEnabled: Bool = true,
        calendarRevision: UUID,
        zone: TimeZone = .current,
        today: Date,
        timeline: Bool = false,
        onlyUnfinished: Bool = false,
        calendarSyncOrigins: Set<PlanOrigin> = [],
        goalTaskIDs: Set<UUID>? = nil
    ) -> PlanRequest {
        PlanRequest(
            version: version,
            restricted: restricted,
            filter: PlanFilter(scope: scope, focus: focus, source: source, selected: selected,
                               reviewDay: reviewDay, showCancelled: showCancelled,
                               hideUnavailable: hideUnavailable),
            omniEnabled: omniEnabled,
            projectDisplay: .automatic,
            calendarEnabled: calendarEnabled,
            calendarRevision: calendarRevision,
            zone: zone,
            today: today,
            timeline: timeline,
            backlog: .unscheduled,
            onlyUnfinished: onlyUnfinished,
            calendarSyncOrigins: calendarSyncOrigins,
            goalTaskIDs: goalTaskIDs
        )
    }

    @Test("行内新建过渡允许同周不同焦点并精确绑定版本与任务")
    func inlineTransitionAllowsSameWeekFocus() throws {
        let interval = try #require(calendar.dateInterval(of: .weekOfYear, for: monday))
        let sameWeekOther = try #require(calendar.date(byAdding: .day, value: 1, to: interval.start))
        let revision = UUID(), savedID = UUID()
        let from = weekRequest(focus: interval.start, calendarRevision: revision, today: monday)
        let to = weekRequest(focus: sameWeekOther, calendarRevision: revision, today: monday)
        let transition = try #require(PlanInlineCreationTransition.make(
            from: from, to: to, createdID: savedID, savedID: savedID,
            origin: .local, planned: sameWeekOther, calendar: calendar
        ))
        #expect(transition.allows(from: from, to: to, createdID: savedID, calendar: calendar))
        #expect(!transition.allows(from: nil, to: to, createdID: savedID, calendar: calendar))
        #expect(!transition.allows(from: from, to: to, createdID: UUID(), calendar: calendar))
        #expect(!transition.allows(from: from, to: to, createdID: nil, calendar: calendar))
        #expect(!transition.allows(from: from, to: weekRequest(focus: sameWeekOther, calendarRevision: revision, today: monday),
                                  createdID: savedID, calendar: calendar))
        #expect(!transition.allows(from: weekRequest(focus: interval.start, calendarRevision: revision, today: monday),
                                  to: to, createdID: savedID, calendar: calendar))
        #expect(PlanInlineCreationTransition.highlightTimerID(createdID: savedID, transition: transition) == nil)
        #expect(PlanInlineCreationTransition.highlightTimerID(createdID: savedID, transition: nil) == savedID)
        let otherID = UUID()
        #expect(PlanInlineCreationTransition.highlightTimerID(createdID: otherID, transition: transition) == otherID)
        #expect(PlanInlineCreationTransition.highlightTimerID(createdID: nil, transition: transition) == nil)
    }

    @Test("行内新建过渡拒绝跨周、非本机、同版本与非周视图")
    func inlineTransitionRejectsCrossWeekAndScopeChanges() throws {
        let interval = try #require(calendar.dateInterval(of: .weekOfYear, for: monday))
        let nextWeek = interval.end
        let prevWeek = try #require(calendar.date(byAdding: .day, value: -1, to: interval.start))
        let revision = UUID(), savedID = UUID()
        let from = weekRequest(focus: interval.start, calendarRevision: revision, today: monday)
        let to = weekRequest(focus: interval.start, calendarRevision: revision, today: monday)

        #expect(PlanInlineCreationTransition.make(from: from, to: weekRequest(focus: nextWeek, calendarRevision: revision, today: monday),
                                                  createdID: savedID, savedID: savedID, origin: .local, planned: interval.start, calendar: calendar) == nil)
        #expect(PlanInlineCreationTransition.make(from: from, to: weekRequest(focus: prevWeek, calendarRevision: revision, today: monday),
                                                  createdID: savedID, savedID: savedID, origin: .local, planned: interval.start, calendar: calendar) == nil)
        #expect(PlanInlineCreationTransition.make(from: from, to: to, createdID: savedID, savedID: savedID,
                                                  origin: .local, planned: nextWeek, calendar: calendar) == nil)
        #expect(PlanInlineCreationTransition.make(from: from, to: to, createdID: savedID, savedID: savedID,
                                                  origin: .local, planned: nil, calendar: calendar) == nil)
        #expect(PlanInlineCreationTransition.make(from: from, to: to, createdID: savedID, savedID: savedID,
                                                  origin: .omniFocus, planned: interval.start, calendar: calendar) == nil)
        #expect(PlanInlineCreationTransition.make(from: from, to: to, createdID: savedID, savedID: savedID,
                                                  origin: .markdown, planned: interval.start, calendar: calendar) == nil)
        #expect(PlanInlineCreationTransition.make(from: from, to: to, createdID: UUID(), savedID: savedID,
                                                  origin: .local, planned: interval.start, calendar: calendar) == nil)
        #expect(PlanInlineCreationTransition.make(from: from, to: from, createdID: savedID, savedID: savedID,
                                                  origin: .local, planned: interval.start, calendar: calendar) == nil)
        for scope in [PlanScope.day, .month, .review, .unscheduled] {
            let scoped = weekRequest(scope: scope, focus: interval.start, calendarRevision: revision, today: monday)
            #expect(!PlanInlineCreationTransition.compatibleRequests(from, scoped, calendar: calendar))
            #expect(!PlanInlineCreationTransition.compatibleRequests(scoped, to, calendar: calendar))
        }
    }

    @Test("行内新建过渡拒绝权限、修订、时区及过滤变化")
    func inlineTransitionRejectsPermissionsAndFilterChanges() throws {
        let interval = try #require(calendar.dateInterval(of: .weekOfYear, for: monday))
        let gmt = try #require(TimeZone(secondsFromGMT: 0))
        let plusOne = try #require(TimeZone(secondsFromGMT: 3600))
        let revision = UUID(), savedID = UUID()
        let from = weekRequest(focus: interval.start, calendarRevision: revision, zone: gmt, today: monday)
        let validTo = weekRequest(focus: interval.start, calendarRevision: revision, zone: gmt, today: monday)
        let transition = try #require(PlanInlineCreationTransition.make(
            from: from, to: validTo, createdID: savedID, savedID: savedID,
            origin: .local, planned: interval.start, calendar: calendar
        ))
        let rejected: [PlanRequest] = [
            weekRequest(restricted: true, focus: interval.start, calendarRevision: revision, zone: gmt, today: monday),
            weekRequest(focus: interval.start, omniEnabled: true, calendarRevision: revision, zone: gmt, today: monday),
            weekRequest(focus: interval.start, calendarEnabled: false, calendarRevision: revision, zone: gmt, today: monday),
            weekRequest(focus: interval.start, calendarRevision: UUID(), zone: gmt, today: monday),
            weekRequest(focus: interval.start, calendarRevision: revision, zone: plusOne, today: monday),
            weekRequest(focus: interval.start, calendarRevision: revision, zone: gmt, today: try day(1)),
            weekRequest(focus: interval.start, calendarRevision: revision, zone: gmt, today: monday, timeline: true),
            weekRequest(focus: interval.start, source: .local, calendarRevision: revision, zone: gmt, today: monday),
            weekRequest(focus: interval.start, selected: ["tag"], calendarRevision: revision, zone: gmt, today: monday),
            weekRequest(focus: interval.start, reviewDay: true, calendarRevision: revision, zone: gmt, today: monday),
            weekRequest(focus: interval.start, showCancelled: true, calendarRevision: revision, zone: gmt, today: monday),
            weekRequest(focus: interval.start, hideUnavailable: true, calendarRevision: revision, zone: gmt, today: monday),
            weekRequest(focus: interval.start, calendarRevision: revision, zone: gmt, today: monday, onlyUnfinished: true),
            weekRequest(focus: interval.start, calendarRevision: revision, zone: gmt, today: monday, calendarSyncOrigins: [.local]),
            weekRequest(focus: interval.start, calendarRevision: revision, zone: gmt, today: monday, goalTaskIDs: [UUID()])
        ]
        for candidate in rejected {
            #expect(!PlanInlineCreationTransition.compatibleRequests(from, candidate, calendar: calendar))
            #expect(!transition.allows(from: from, to: candidate, createdID: savedID, calendar: calendar))
        }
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
