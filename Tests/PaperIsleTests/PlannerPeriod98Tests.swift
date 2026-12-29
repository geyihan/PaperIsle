import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("任务看板与四象限统一时间窗口")
struct PlannerPeriod98Tests {
    private enum Sample {
        static let calendar = PlanPolicy.calendar
        static let year = 2025
        static let march = 3
        static let april = 4
        static let marchDay = 31
        static let aprilFirst = 1
        static let aprilSecond = 2
        static let aprilThird = 3
        static let partHour = 9
        static let partMinutes = 30
        static let completedMorningHour = 10
        static let referenceHour = 18
        static let futureCompletedHour = 22
        static let beforeMidnightHour = 23
        static let afterMidnightHour = 1
        static let midSpanMinutes = 30
        static let futureWorkEndHour = 10
        static let firstPartIndex = 0
        static let secondPartIndex = 1
        static let singlePartCount = 1
        static let splitPartCount = 2
        static let splitTitle = "分段跨月任务"
        static let unscheduledTitle = "无日期任务"
        static let marchPlannedTitle = "三月计划任务"
        static let aprilPlannedTitle = "四月计划任务"
        static let completedTitle = "完成日期优先任务"
        static let futureCompletedTitle = "未来完成任务"
        static let midnightWorkTitle = "跨午夜投入任务"
        static let futureWorkTitle = "未来投入任务"
    }

    private func makeDate(year: Int = Sample.year, month: Int, day: Int,
                          hour: Int = .zero, minute: Int = .zero) throws -> Date {
        try #require(Sample.calendar.date(from: DateComponents(year: year, month: month, day: day,
                                                               hour: hour, minute: minute)))
    }

    private func dayInterval(for day: Date) throws -> DateInterval {
        try #require(Sample.calendar.dateInterval(of: .day, for: day))
    }

    private func monthInterval(for day: Date) throws -> DateInterval {
        try #require(Sample.calendar.dateInterval(of: .month, for: day))
    }

    private func quadrantIDs(items: [PlanItem], horizon: PlanQuadrantHorizon = .allActive,
                             today: Date, now: Date, period: TaskBoardPeriod? = nil) throws -> [UUID] {
        try PlanQuadrantProjection.build(items: items, preferences: .init(), filter: .init(),
            catalog: nil, config: .init(horizon: horizon), today: today, period: period, now: now)
            .unassigned.map(\.id)
    }

    private func makeSplitItem(firstDay: Date, secondDay: Date) throws -> PlanItem {
        var item = PlanItem(title: Sample.splitTitle)
        try item.setScheduleParts([
            PlanSchedulePart(day: firstDay, clock: PlanClock(hour: Sample.partHour, minute: .zero),
                             minutes: Sample.partMinutes),
            PlanSchedulePart(day: secondDay, clock: PlanClock(hour: Sample.partHour, minute: .zero),
                             minutes: Sample.partMinutes)
        ])
        return item
    }

    @Test("分段任务首段镜像、后段可见且间隔日不可见")
    func splitPartsAndGapDay() throws {
        let march31 = try makeDate(month: Sample.march, day: Sample.marchDay)
        let april1 = try makeDate(month: Sample.april, day: Sample.aprilFirst)
        let april2 = try makeDate(month: Sample.april, day: Sample.aprilSecond)
        let reference = try makeDate(month: Sample.april, day: Sample.aprilSecond, hour: Sample.referenceHour)
        let split = try makeSplitItem(firstDay: march31, secondDay: april2)

        let firstMetrics = TaskBoardPeriod.metrics(in: try dayInterval(for: march31), for: split,
                                                   inheritedDay: nil, explicitEnd: nil,
                                                   deadline: nil, now: reference)
        #expect(firstMetrics.inPeriod)
        #expect(firstMetrics.firstPartIndex == Sample.firstPartIndex)
        #expect(firstMetrics.partCount == Sample.singlePartCount)
        #expect(firstMetrics.totalParts == Sample.splitPartCount)
        #expect(try quadrantIDs(items: [split], horizon: .today, today: march31, now: reference) == [split.id])

        let gapMetrics = TaskBoardPeriod.metrics(in: try dayInterval(for: april1), for: split,
                                                 inheritedDay: nil, explicitEnd: nil,
                                                 deadline: nil, now: reference)
        #expect(!gapMetrics.inPeriod)
        #expect(gapMetrics.firstPartIndex == nil)
        #expect(gapMetrics.partCount == .zero)
        #expect(try quadrantIDs(items: [split], horizon: .today, today: april1, now: reference).isEmpty)

        let secondMetrics = TaskBoardPeriod.metrics(in: try dayInterval(for: april2), for: split,
                                                    inheritedDay: nil, explicitEnd: nil,
                                                    deadline: nil, now: reference)
        #expect(secondMetrics.inPeriod)
        #expect(secondMetrics.firstPartIndex == Sample.secondPartIndex)
        #expect(secondMetrics.partCount == Sample.singlePartCount)
        #expect(try quadrantIDs(items: [split], horizon: .today, today: april2, now: reference) == [split.id])
    }

    @Test("自然月、跨月与半开区间边界")
    func currentMonthCrossMonthAndHalfOpenBoundary() throws {
        let march31 = try makeDate(month: Sample.march, day: Sample.marchDay)
        let april1 = try makeDate(month: Sample.april, day: Sample.aprilFirst)
        let april2 = try makeDate(month: Sample.april, day: Sample.aprilSecond)
        let reference = try makeDate(month: Sample.april, day: Sample.aprilSecond, hour: Sample.referenceHour)

        let marchSpan = try monthInterval(for: march31)
        let march = TaskBoardPeriod(unit: .month, focus: march31)
        let april = TaskBoardPeriod(unit: .month, focus: april1)
        #expect(march.interval == marchSpan)

        let split = try makeSplitItem(firstDay: march31, secondDay: april2)
        let marchOnly = PlanItem(title: Sample.marchPlannedTitle, planned: march31)
        let aprilOnly = PlanItem(title: Sample.aprilPlannedTitle, planned: april1)
        let items = [split, marchOnly, aprilOnly]

        let marchIDs = Set(try quadrantIDs(items: items, horizon: .noDate, today: april1, now: reference, period: march))
        #expect(marchIDs == [split.id, marchOnly.id])

        let aprilIDs = Set(try quadrantIDs(items: items, horizon: .today, today: march31, now: reference, period: april))
        #expect(aprilIDs == [split.id, aprilOnly.id])

        let week = TaskBoardPeriod(unit: .week, focus: march31)
        let weekIDs = try quadrantIDs(items: items, today: april2, now: reference, period: week)
        #expect(weekIDs.count == items.count && Set(weekIDs) == Set(items.map(\.id)))
        #expect(try quadrantIDs(items: items, horizon: .currentWeek, today: march31, now: reference) == weekIDs)
        #expect(try quadrantIDs(items: items, horizon: .nextSevenDays, today: april2, now: reference) == [split.id])

        let boundaryMetrics = TaskBoardPeriod.metrics(in: marchSpan, for: aprilOnly,
                                                      inheritedDay: nil, explicitEnd: nil,
                                                      deadline: nil, now: reference)
        #expect(!boundaryMetrics.inPeriod)
    }

    @Test("全部待办与无日期筛选")
    func allActiveAndNoDate() throws {
        let march31 = try makeDate(month: Sample.march, day: Sample.marchDay)
        let april2 = try makeDate(month: Sample.april, day: Sample.aprilSecond)
        let reference = try makeDate(month: Sample.april, day: Sample.aprilSecond, hour: Sample.referenceHour)

        let unscheduled = PlanItem(title: Sample.unscheduledTitle)
        let planned = PlanItem(title: Sample.marchPlannedTitle, planned: march31)
        let split = try makeSplitItem(firstDay: march31, secondDay: april2)
        let items = [unscheduled, planned, split]

        let allIDs = Set(try quadrantIDs(items: items, horizon: .allActive, today: march31, now: reference))
        #expect(allIDs == [unscheduled.id, planned.id, split.id])

        let noDateIDs = try quadrantIDs(items: items, horizon: .noDate, today: march31, now: reference)
        #expect(noDateIDs == [unscheduled.id])
    }

    @Test("已完成按完成日期判定且未来完成不可见")
    func completedDateAndFutureVisibility() throws {
        let march31 = try makeDate(month: Sample.march, day: Sample.marchDay)
        let april1 = try makeDate(month: Sample.april, day: Sample.aprilFirst)
        let april2 = try makeDate(month: Sample.april, day: Sample.aprilSecond)
        let completedAt = try makeDate(month: Sample.april, day: Sample.aprilFirst,
                                         hour: Sample.completedMorningHour)
        let futureCompletedAt = try makeDate(month: Sample.april, day: Sample.aprilSecond,
                                               hour: Sample.futureCompletedHour)
        let reference = try makeDate(month: Sample.april, day: Sample.aprilSecond, hour: Sample.referenceHour)

        let done = PlanItem(title: Sample.completedTitle, status: .done,
                            planned: march31, completed: completedAt)
        let futureDone = PlanItem(title: Sample.futureCompletedTitle, status: .done,
                                  planned: april2, completed: futureCompletedAt)
        let items = [done, futureDone]

        #expect(try quadrantIDs(items: items, horizon: .today, today: march31, now: reference).isEmpty)
        let march = TaskBoardPeriod(unit: .month, focus: march31)
        #expect(try quadrantIDs(items: items, today: march31, now: reference, period: march).isEmpty)
        #expect(try quadrantIDs(items: items, horizon: .today, today: april1, now: reference) == [done.id])
        #expect(try quadrantIDs(items: items, horizon: .today, today: april2, now: reference).isEmpty)
        let april = TaskBoardPeriod(unit: .month, focus: april1)
        #expect(try quadrantIDs(items: items, today: april1, now: reference, period: april) == [done.id])
    }

    @Test("跨午夜投入按截断区间分割且未来投入不可见")
    func crossMidnightWorkLogAndFutureCutoff() throws {
        let march31 = try makeDate(month: Sample.march, day: Sample.marchDay)
        let april1 = try makeDate(month: Sample.april, day: Sample.aprilFirst)
        let april2 = try makeDate(month: Sample.april, day: Sample.aprilSecond)
        let spanStart = try makeDate(month: Sample.march, day: Sample.marchDay,
                                       hour: Sample.beforeMidnightHour)
        let spanEnd = try makeDate(month: Sample.april, day: Sample.aprilFirst,
                                     hour: Sample.afterMidnightHour)
        let midSpanNow = try makeDate(month: Sample.april, day: Sample.aprilFirst,
                                        minute: Sample.midSpanMinutes)
        let reference = try makeDate(month: Sample.april, day: Sample.aprilSecond, hour: Sample.referenceHour)

        var midnight = PlanItem(title: Sample.midnightWorkTitle)
        try midnight.recordWork(.init(kind: .manual, spans: [.init(start: spanStart, end: spanEnd)]))

        let marchSeconds = TaskBoardPeriod.actualSeconds(for: midnight, in: try dayInterval(for: march31),
                                                         now: reference)
        let aprilSeconds = TaskBoardPeriod.actualSeconds(for: midnight, in: try dayInterval(for: april1),
                                                         now: reference)
        #expect(marchSeconds == Int(april1.timeIntervalSince(spanStart)))
        #expect(aprilSeconds == Int(spanEnd.timeIntervalSince(april1)))
        #expect(try quadrantIDs(items: [midnight], horizon: .today, today: march31, now: reference) == [midnight.id])
        #expect(try quadrantIDs(items: [midnight], horizon: .today, today: april1, now: reference) == [midnight.id])
        #expect(try quadrantIDs(items: [midnight], horizon: .today, today: april2, now: reference).isEmpty)

        let cappedSeconds = TaskBoardPeriod.actualSeconds(for: midnight, in: try dayInterval(for: april1),
                                                          now: midSpanNow)
        #expect(cappedSeconds == Int(midSpanNow.timeIntervalSince(april1)))

        let futureStart = try makeDate(month: Sample.april, day: Sample.aprilThird,
                                         hour: Sample.partHour)
        let futureEnd = try makeDate(month: Sample.april, day: Sample.aprilThird,
                                       hour: Sample.futureWorkEndHour)
        var futureWork = PlanItem(title: Sample.futureWorkTitle)
        try futureWork.recordWork(.init(kind: .manual, spans: [.init(start: futureStart, end: futureEnd)]))
        let futureDay = try makeDate(month: Sample.april, day: Sample.aprilThird)
        let futureMetrics = TaskBoardPeriod.metrics(in: try dayInterval(for: futureDay), for: futureWork,
                                                    inheritedDay: nil, explicitEnd: nil,
                                                    deadline: nil, now: reference)
        #expect(futureMetrics.actualSeconds == .zero)
        #expect(!futureMetrics.inPeriod)
    }

    @Test("越界日期拒绝并安全返回空指标")
    func outOfBoundsDatesRejected() throws {
        let april1 = try makeDate(month: Sample.april, day: Sample.aprilFirst)
        let item = PlanItem(title: Sample.unscheduledTitle, planned: april1)
        let interval = try dayInterval(for: april1)

        #expect(throws: (any Error).self) {
            _ = try quadrantIDs(items: [item], horizon: .today, today: april1, now: .distantFuture)
        }
        #expect(throws: (any Error).self) {
            _ = try quadrantIDs(items: [item], horizon: .today, today: april1, now: .distantPast)
        }
        #expect(throws: (any Error).self) {
            _ = try quadrantIDs(items: [item], today: april1, now: april1, period: .init(focus: .distantPast))
        }

        let invalidMetrics = TaskBoardPeriod.metrics(in: interval, for: item, inheritedDay: nil,
                                                     explicitEnd: nil, deadline: nil, now: .distantFuture)
        #expect(!invalidMetrics.inPeriod)
        #expect(invalidMetrics.actualSeconds == .zero)
    }
}


@Suite("四象限与看板的日期投影")
struct PlannerPeriodLinkTests {
    private enum Fixture {
        static let day = PlanPolicy.calendar.startOfDay(for: ActionFixture.now)
        static let child = "practice", parent = "lesson", cleared = "unscheduled"
        static let duration = 3
        static let project = "内容提纲", lesson = "练习", other = "复习"
    }

    @Test("继承上级计划日和清除覆盖与看板一致，筛选关闭外部来源时不会借用旧目录")
    func inheritedAndCleared() throws {
        var parent = ActionFixture.item(Fixture.parent)
        parent.planned = Fixture.day
        parent.remotePlan = Fixture.day
        let child = ActionFixture.item(Fixture.child)
        var cleared = ActionFixture.item(Fixture.cleared)
        cleared.remotePlan = Fixture.day
        let items = [child, cleared, parent]
        var catalog = ActionFixture.catalog(items, parents: [Fixture.child: Fixture.parent, Fixture.cleared: Fixture.parent])
        catalog.plannedDates = [Fixture.parent: Fixture.day, Fixture.cleared: Fixture.day]
        let period = TaskBoardPeriod(focus: Fixture.day)
        let scope = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true, now: ActionFixture.now)
        let board = try TaskBoardProjection(scope: scope, state: .init(), period: period)
        func matches(_ horizon: PlanQuadrantHorizon, enabled: Bool = true) throws -> [PlanItem] {
            let result = try PlanQuadrantProjection.build(items: items, preferences: .init(), filter: .init(),
                catalog: catalog, config: .init(horizon: horizon), today: Fixture.day,
                omniEnabled: enabled, now: ActionFixture.now)
            return result.unassigned.map(\.item)
        }
        #expect(board.displayed == [child.reviewIdentity])
        let selected = try matches(.today)
        #expect(selected.contains(child) && selected.contains(parent) && !selected.contains(cleared))
        #expect(try matches(.noDate) == [cleared])
        #expect(try matches(.today, enabled: false).isEmpty)
    }

    @Test("同一时间窗口取实际工期和上级截止，未填工期的长估时不占下一天")
    func explicitDaysAndDue() throws {
        let tomorrow = TaskBoardPeriod(focus: Fixture.day).interval.end
        let parent = PlanItem(title: Fixture.project, due: tomorrow)
        let child = PlanItem(title: Fixture.lesson, localParentID: parent.id)
        let course = PlanItem(title: Fixture.other, planned: Fixture.day, durationDays: Fixture.duration)
        let estimate = PlanItem(title: Fixture.lesson, planned: Fixture.day,
                                estimatedMinutes: Fixture.duration * PlanCapacitySettings.defaultWorkMinutes)
        let milestone = PlanItem(title: Fixture.project, planned: Fixture.day, tags: [ActionFixture.wait],
                                 durationDays: Fixture.duration)
        var preferences = PlanPreferences()
        preferences.capacitySettings = PlanCapacitySettings(milestoneTagID: ActionFixture.wait.id)
        let items = [parent, child, course, estimate, milestone]
        let period = TaskBoardPeriod(focus: tomorrow)
        let scope = try TaskBoardScope(items: items, catalog: nil, version: UUID(), enabled: false,
                                       preferences: preferences, now: ActionFixture.now)
        let board = try TaskBoardProjection(scope: scope, state: .init(), period: period)
        let result = try PlanQuadrantProjection.build(items: items, preferences: preferences, filter: .init(),
            catalog: nil, config: .init(), today: Fixture.day, period: period, now: ActionFixture.now)
        #expect(board.displayed == [child.reviewIdentity, course.reviewIdentity])
        #expect(Set(result.unassigned.map(\.id)) == [child.id, parent.id, course.id])
    }

    @Test("全部待办和明天都用上级生效截止日分组、排序，保留子任务自身日期")
    func effectiveDeadlineGroups() throws {
        let tomorrow = TaskBoardPeriod(focus: Fixture.day).interval.end
        let period = TaskBoardPeriod(focus: tomorrow)
        let tag = try PlanFacet.local(PlanQuadrant.q2.title)
        let config = PlanQuadrantConfig(tagIDs: [.q2: tag.id], groupMode: .dueDate)
        let parent = PlanItem(title: Fixture.project, due: tomorrow)
        let child = PlanItem(title: Fixture.lesson, tags: [tag], localParentID: parent.id)
        let later = PlanItem(title: Fixture.other, due: period.interval.end, tags: [tag], localParentID: parent.id)
        let scheduled = PlanItem(title: Fixture.project, planned: tomorrow, tags: [tag])
        let inputs: [TaskBoardPeriod?] = [nil, period]
        for cursor in inputs {
            let result = try PlanQuadrantProjection.build(items: [scheduled, child, later, parent],
                preferences: .init(), filter: .init(), catalog: nil, config: config,
                today: Fixture.day, period: cursor, now: ActionFixture.now)
            let rows = try #require(result.buckets[.q2])
            #expect(rows.map(\.item) == [child, later, scheduled])
            #expect(rows.map(\.effectiveDue) == [tomorrow, tomorrow, nil])
            let card = try PlanQuadrantPage.Card(rows, labels: result.projectLabels, mode: config.groupMode)
            #expect(card.sections.first?.title == WeekPolicy.key(tomorrow))
            #expect(card.sections.first?.rows.map(\.id) == [child.id, later.id])
            #expect(card.sections.last?.rows.map(\.id) == [scheduled.id])
        }
    }

    @Test("父子各自投入只计一次，跨任务的日志重放不进入周期统计")
    func parentEffortAndDuplicate() throws {
        let period = TaskBoardPeriod(focus: Fixture.day)
        let midpoint = Fixture.day.addingTimeInterval(TimeInterval(PlanWorkPolicy.secondsPerMinute))
        let end = midpoint.addingTimeInterval(TimeInterval(PlanWorkPolicy.secondsPerMinute))
        var parent = PlanItem(title: Fixture.project)
        var child = PlanItem(title: Fixture.lesson, localParentID: parent.id)
        let session = PlanWorkSession(kind: .manual, spans: [.init(start: Fixture.day, end: midpoint)])
        try parent.recordWork(session)
        try child.recordWork(.init(kind: .manual, spans: [.init(start: midpoint, end: end)]))
        let items = [parent, child]
        let scope = try TaskBoardScope(items: items, catalog: nil, version: UUID(), enabled: false, now: end)
        let board = try TaskBoardProjection(scope: scope, state: .init(), period: period)
        #expect(board.displayed == [child.reviewIdentity])
        #expect(board.summary.actualSeconds == Int(end.timeIntervalSince(Fixture.day)))
        let result = try PlanQuadrantProjection.build(items: items, preferences: .init(), filter: .init(),
            catalog: nil, config: .init(), today: Fixture.day, period: period, now: end)
        #expect(Set(result.unassigned.map(\.id)) == [child.id, parent.id])
        var duplicate = PlanItem(title: Fixture.other)
        try duplicate.recordWork(session)
        let replayed = items + [duplicate]
        #expect(throws: Problem.self) {
            _ = try PlanQuadrantProjection.build(items: replayed, preferences: .init(), filter: .init(),
                catalog: nil, config: .init(), today: Fixture.day, period: period, now: end)
        }
    }

    @Test("翻页时重算日期过滤，未分级搜索不能保留已隐藏任务的定位索引")
    func indexInvalidation() throws {
        let period = TaskBoardPeriod(focus: Fixture.day)
        let next = TaskBoardPeriod(focus: period.interval.end)
        let tag = try PlanFacet.local(PlanQuadrant.q2.title)
        let config = PlanQuadrantConfig(tagIDs: [.q2: tag.id], showUnassignedRail: true)
        let first = PlanItem(title: Fixture.lesson, planned: period.focus, tags: [tag])
        let second = PlanItem(title: Fixture.other, planned: next.focus)
        let request = PlanRequest(version: UUID(), restricted: false, filter: PlanFilter(), omniEnabled: false,
            projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(), zone: .current,
            today: Fixture.day, timeline: false, backlog: .unscheduled)
        var input = PlanQuadrantPage.Input(request: request, config: config, query: "", railQuery: "", period: period)
        func page(_ previous: PlanQuadrantPage? = nil) throws -> PlanQuadrantPage {
            try PlanQuadrantPage(input: input, items: [first, second], preferences: .init(quadrantConfig: config),
                                 catalog: nil, dependencies: [], pending: false, previous: previous)
        }
        let today = try page()
        #expect(today.row(for: first.id)?.item == first && today.row(for: second.id) == nil)
        input.period = next
        let tomorrow = try page(today)
        #expect(tomorrow.row(for: first.id) == nil && tomorrow.row(for: second.id)?.item == second)
        input = .init(request: request, config: config, query: "", railQuery: first.title, period: next)
        let hidden = try page(tomorrow)
        #expect(hidden.row(for: second.id) == nil && hidden.rows.isEmpty)
    }
}
