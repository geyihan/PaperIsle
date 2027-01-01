import Foundation
import Testing
@testable import IslePlanning

struct GoalEffortIntegrationTests {
    private enum Sample {
        static let newYorkTimeZoneID = "America/New_York"
        static let shanghaiTimeZoneID = "Asia/Shanghai"
        static let utcTimeZoneID = "UTC"
        static let springDSTStartWeekKey = "2026-03-02"
        static let fallBackDSTStartWeekKey = "2026-10-26"
        static let standardStartWeekKey = "2026-06-01"
        static let springWeekSeconds = 601_200
        static let standardWeekSeconds = 604_800
        static let fallBackWeekSeconds = 608_400
        static let executionWeeks = 2
        static let reviewWeeks = 1
        static let earlyEndReason = "提前达成阶段目标"
    }

    private static func localMidnight(
        year: Int,
        month: Int,
        day: Int,
        timeZoneID: String
    ) throws -> Date {
        let timeZone = try #require(TimeZone(identifier: timeZoneID))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return try #require(calendar.date(from: DateComponents(
            timeZone: timeZone,
            year: year,
            month: month,
            day: day,
            hour: 0,
            minute: 0,
            second: 0
        )))
    }

    private static func makeCycle(
        timeZoneID: String,
        startWeekKey: String,
        activatedAt: Date,
        endedEarlyAt: Date? = nil,
        endReason: String? = nil
    ) -> GoalCycle {
        GoalCycle(
            title: "周期目标回归测试",
            timeZoneID: timeZoneID,
            startWeekKey: startWeekKey,
            executionWeeks: Sample.executionWeeks,
            reviewWeeks: Sample.reviewWeeks,
            status: .active,
            activatedAt: activatedAt,
            endedEarlyAt: endedEarlyAt,
            endReason: endReason,
            checkpointWeeks: []
        )
    }

    private static func makeLink(
        cycleID: UUID,
        goalID: UUID,
        taskID: UUID,
        reviewIdentity: UUID,
        isPrimaryGoal: Bool = true,
        linkedAt: Date,
        unlinkedAt: Date? = nil
    ) -> GoalTaskLink {
        GoalTaskLink(
            cycleID: cycleID,
            goalID: goalID,
            taskID: taskID,
            reviewIdentity: reviewIdentity,
            origin: .local,
            isPrimaryGoal: isPrimaryGoal,
            linkedAt: linkedAt,
            unlinkedAt: unlinkedAt
        )
    }

    @Test("春季夏令时周长与跨周工时分配")
    func springDSTWindowAndCrossWeekSplit() throws {
        let expectedStart = try Self.localMidnight(
            year: 2026,
            month: 3,
            day: 2,
            timeZoneID: Sample.newYorkTimeZoneID
        )
        let cycle = Self.makeCycle(
            timeZoneID: Sample.newYorkTimeZoneID,
            startWeekKey: Sample.springDSTStartWeekKey,
            activatedAt: expectedStart
        )
        let windows = try GoalCycleCalendar.windows(for: cycle)
        try #require(windows.count == Sample.executionWeeks + Sample.reviewWeeks)

        let springWeek = windows[0]
        let nextWeek = windows[1]
        let reviewWeek = windows[2]
        #expect(springWeek.start == expectedStart)
        #expect(springWeek.endExclusive == nextWeek.start)
        #expect(nextWeek.endExclusive == reviewWeek.start)
        #expect(nextWeek.index == springWeek.index + 1)
        #expect(!springWeek.isReviewWeek)
        #expect(!nextWeek.isReviewWeek)
        #expect(reviewWeek.isReviewWeek)
        #expect(springWeek.endExclusive.timeIntervalSince(springWeek.start) == Double(Sample.springWeekSeconds))
        #expect(nextWeek.endExclusive.timeIntervalSince(nextWeek.start) == Double(Sample.standardWeekSeconds))

        let goalID = UUID()
        let taskID = UUID()
        let session = [[DateInterval(start: springWeek.endExclusive.addingTimeInterval(-120), duration: 300)]]
        let link = Self.makeLink(
            cycleID: cycle.id,
            goalID: goalID,
            taskID: taskID,
            reviewIdentity: taskID,
            linkedAt: springWeek.start,
            unlinkedAt: nextWeek.endExclusive
        )

        let springTask = GoalTaskSnapshot(
            id: taskID,
            actualSecondsInWeek: 120,
            workSessions: session
        )
        let springEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: springWeek,
            tasks: [springTask],
            links: [link],
            now: nextWeek.endExclusive
        )
        #expect(springEffort.totalMinutes == 2)
        #expect(springEffort.minutesByGoal == [goalID: 2])
        #expect(springEffort.moveEvents == 0)

        let nextTask = GoalTaskSnapshot(
            id: taskID,
            actualSecondsInWeek: 180,
            workSessions: session
        )
        let nextEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: nextWeek,
            tasks: [nextTask],
            links: [link],
            now: nextWeek.endExclusive
        )
        #expect(nextEffort.totalMinutes == 3)
        #expect(nextEffort.minutesByGoal == [goalID: 3])
        #expect(nextEffort.moveEvents == 0)

        let exactCapTask = GoalTaskSnapshot(id: taskID, actualSecondsInWeek: Sample.springWeekSeconds)
        let exactCapEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: springWeek,
            tasks: [exactCapTask],
            links: [link],
            now: nextWeek.endExclusive
        )
        #expect(exactCapEffort.totalMinutes == 10_020)
        #expect(exactCapEffort.minutesByGoal == [goalID: 10_020])

        let overflowTask = GoalTaskSnapshot(id: taskID, actualSecondsInWeek: Sample.springWeekSeconds + 1)
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try GoalSettlementEngine.weeklyEffort(
                cycle: cycle,
                week: springWeek,
                tasks: [overflowTask],
                links: [link],
                now: nextWeek.endExclusive
            )
        }
    }

    @Test("秋季夏令时回拨周长与复盘周归零")
    func fallBackDSTWindowAndReviewWeek() throws {
        let expectedStart = try Self.localMidnight(
            year: 2026,
            month: 10,
            day: 26,
            timeZoneID: Sample.newYorkTimeZoneID
        )
        let cycle = Self.makeCycle(
            timeZoneID: Sample.newYorkTimeZoneID,
            startWeekKey: Sample.fallBackDSTStartWeekKey,
            activatedAt: expectedStart
        )
        let windows = try GoalCycleCalendar.windows(for: cycle)
        try #require(windows.count == Sample.executionWeeks + Sample.reviewWeeks)

        let fallBackWeek = windows[0]
        let nextWeek = windows[1]
        let reviewWeek = windows[2]
        #expect(fallBackWeek.start == expectedStart)
        #expect(fallBackWeek.endExclusive == nextWeek.start)
        #expect(fallBackWeek.endExclusive.timeIntervalSince(fallBackWeek.start) == Double(Sample.fallBackWeekSeconds))
        #expect(nextWeek.endExclusive.timeIntervalSince(nextWeek.start) == Double(Sample.standardWeekSeconds))

        let goalID = UUID()
        let taskID = UUID()
        let link = Self.makeLink(
            cycleID: cycle.id,
            goalID: goalID,
            taskID: taskID,
            reviewIdentity: taskID,
            linkedAt: fallBackWeek.start,
            unlinkedAt: reviewWeek.endExclusive
        )

        let fullWeekTask = GoalTaskSnapshot(id: taskID, actualSecondsInWeek: Sample.fallBackWeekSeconds)
        let fullWeekEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: fallBackWeek,
            tasks: [fullWeekTask],
            links: [link],
            now: reviewWeek.endExclusive
        )
        #expect(fullWeekEffort.totalMinutes == 10_140)
        #expect(fullWeekEffort.minutesByGoal == [goalID: 10_140])

        let overflowTask = GoalTaskSnapshot(id: taskID, actualSecondsInWeek: Sample.fallBackWeekSeconds + 1)
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try GoalSettlementEngine.weeklyEffort(
                cycle: cycle,
                week: fallBackWeek,
                tasks: [overflowTask],
                links: [link],
                now: reviewWeek.endExclusive
            )
        }

        let crossSession = [[DateInterval(start: fallBackWeek.endExclusive.addingTimeInterval(-180), duration: 420)]]
        let week0CrossEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: fallBackWeek,
            tasks: [GoalTaskSnapshot(id: taskID, actualSecondsInWeek: 180, workSessions: crossSession)],
            links: [link],
            now: reviewWeek.endExclusive
        )
        let week1CrossEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: nextWeek,
            tasks: [GoalTaskSnapshot(id: taskID, actualSecondsInWeek: 240, workSessions: crossSession)],
            links: [link],
            now: reviewWeek.endExclusive
        )
        #expect(week0CrossEffort.totalMinutes == 3)
        #expect(week0CrossEffort.minutesByGoal == [goalID: 3])
        #expect(week1CrossEffort.totalMinutes == 4)
        #expect(week1CrossEffort.minutesByGoal == [goalID: 4])

        let reviewEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: reviewWeek,
            tasks: [GoalTaskSnapshot(id: taskID, actualSecondsInWeek: 600, moveEventsInWeek: 2)],
            links: [link],
            now: reviewWeek.endExclusive
        )
        #expect(reviewEffort.totalMinutes == 0)
        #expect(reviewEffort.minutesByGoal.isEmpty)
        #expect(reviewEffort.moveEvents == 0)
    }

    @Test("启用与提前截止裁剪工时和归属区间")
    func activationAndEarlyEndClipping() throws {
        let weekStart = try Self.localMidnight(
            year: 2026,
            month: 6,
            day: 1,
            timeZoneID: Sample.shanghaiTimeZoneID
        )
        let activatedAt = weekStart.addingTimeInterval(600)
        let endedEarlyAt = weekStart.addingTimeInterval(1_800)
        let switchAt = weekStart.addingTimeInterval(1_200)
        let cycle = Self.makeCycle(
            timeZoneID: Sample.shanghaiTimeZoneID,
            startWeekKey: Sample.standardStartWeekKey,
            activatedAt: activatedAt,
            endedEarlyAt: endedEarlyAt,
            endReason: Sample.earlyEndReason
        )
        let windows = try GoalCycleCalendar.windows(for: cycle)
        try #require(windows.count == Sample.executionWeeks + Sample.reviewWeeks)
        let firstWeek = windows[0]
        let secondWeek = windows[1]

        let goalA = UUID()
        let goalB = UUID()
        let goalC = UUID()
        let taskID = UUID()
        let task = GoalTaskSnapshot(
            id: taskID,
            actualSecondsInWeek: 1_200,
            moveEventsInWeek: 2,
            workSessions: [[
                DateInterval(start: weekStart.addingTimeInterval(300), duration: 600),
                DateInterval(start: weekStart.addingTimeInterval(1_500), duration: 600)
            ]]
        )
        let links = [
            Self.makeLink(
                cycleID: cycle.id,
                goalID: goalA,
                taskID: taskID,
                reviewIdentity: taskID,
                linkedAt: weekStart,
                unlinkedAt: switchAt
            ),
            Self.makeLink(
                cycleID: cycle.id,
                goalID: goalB,
                taskID: taskID,
                reviewIdentity: taskID,
                linkedAt: switchAt,
                unlinkedAt: weekStart.addingTimeInterval(2_200)
            ),
            Self.makeLink(
                cycleID: cycle.id,
                goalID: goalC,
                taskID: taskID,
                reviewIdentity: taskID,
                linkedAt: weekStart.addingTimeInterval(1_900),
                unlinkedAt: weekStart.addingTimeInterval(2_500)
            )
        ]

        let fullClipped = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: firstWeek,
            tasks: [task],
            links: links,
            now: firstWeek.endExclusive
        )
        #expect(fullClipped.totalMinutes == 10)
        #expect(fullClipped.minutesByGoal == [goalA: 5, goalB: 5])
        #expect(fullClipped.moveEvents == 2)

        let nowClipped = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: firstWeek,
            tasks: [task],
            links: links,
            now: weekStart.addingTimeInterval(840)
        )
        #expect(nowClipped.totalMinutes == 4)
        #expect(nowClipped.minutesByGoal == [goalA: 4])
        #expect(nowClipped.moveEvents == 2)

        let afterEnd = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: secondWeek,
            tasks: [task],
            links: links,
            now: secondWeek.endExclusive
        )
        #expect(afterEnd.totalMinutes == 0)
        #expect(afterEnd.minutesByGoal.isEmpty)
        #expect(afterEnd.moveEvents == 0)
    }

    @Test("单会话跨暂停毫秒进位与多会话区别")
    func millisecondCarrySingleSessionVsSeparateSessions() throws {
        let weekStart = try Self.localMidnight(
            year: 2026,
            month: 6,
            day: 1,
            timeZoneID: Sample.utcTimeZoneID
        )
        let cycle = Self.makeCycle(
            timeZoneID: Sample.utcTimeZoneID,
            startWeekKey: Sample.standardStartWeekKey,
            activatedAt: weekStart
        )
        let windows = try GoalCycleCalendar.windows(for: cycle)
        let week = try #require(windows.first)
        let base = week.start.addingTimeInterval(3_600)
        let span1 = DateInterval(start: base, duration: 59.75)
        let span2 = DateInterval(start: base.addingTimeInterval(90), duration: 60.5)
        let span3 = DateInterval(start: base.addingTimeInterval(180), duration: 59.75)
        let split = base.addingTimeInterval(90.25)

        let goalA = UUID()
        let goalB = UUID()
        let taskID = UUID()
        let links = [
            Self.makeLink(
                cycleID: cycle.id,
                goalID: goalA,
                taskID: taskID,
                reviewIdentity: taskID,
                linkedAt: week.start,
                unlinkedAt: split
            ),
            Self.makeLink(
                cycleID: cycle.id,
                goalID: goalB,
                taskID: taskID,
                reviewIdentity: taskID,
                linkedAt: split,
                unlinkedAt: week.endExclusive
            )
        ]

        let singleSessionTask = GoalTaskSnapshot(
            id: taskID,
            actualSecondsInWeek: 180,
            workSessions: [[span1, span2, span3]]
        )
        let singleEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: week,
            tasks: [singleSessionTask],
            links: links,
            now: week.endExclusive
        )
        #expect(singleEffort.totalMinutes == 3)
        #expect(singleEffort.minutesByGoal == [goalA: 1, goalB: 2])

        let shortCapSingleTask = GoalTaskSnapshot(
            id: taskID,
            actualSecondsInWeek: 179,
            workSessions: [[span1, span2, span3]]
        )
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try GoalSettlementEngine.weeklyEffort(
                cycle: cycle,
                week: week,
                tasks: [shortCapSingleTask],
                links: links,
                now: week.endExclusive
            )
        }

        let separateSessionsTask = GoalTaskSnapshot(
            id: taskID,
            actualSecondsInWeek: 178,
            workSessions: [[span1], [span2], [span3]]
        )
        let separateEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: week,
            tasks: [separateSessionsTask],
            links: links,
            now: week.endExclusive
        )
        #expect(separateEffort.totalMinutes == 2)
        #expect(separateEffort.minutesByGoal == [goalA: 0, goalB: 1])
    }

    @Test("过滤不可见失联并按来源标识去重")
    func filtersUnavailableAndDeduplicatesOccurrence() throws {
        let weekStart = try Self.localMidnight(
            year: 2026,
            month: 6,
            day: 1,
            timeZoneID: Sample.utcTimeZoneID
        )
        let cycle = Self.makeCycle(
            timeZoneID: Sample.utcTimeZoneID,
            startWeekKey: Sample.standardStartWeekKey,
            activatedAt: weekStart
        )
        let windows = try GoalCycleCalendar.windows(for: cycle)
        let week = try #require(windows.first)
        let base = week.start.addingTimeInterval(3_600)

        let sharedIdentity = UUID()
        let otherIdentity = UUID()
        let firstValidID = UUID()
        let otherValidID = UUID()
        let goalA = UUID()
        let goalB = UUID()
        let goalC = UUID()

        let tasks = [
            GoalTaskSnapshot(
                id: UUID(),
                reviewIdentity: sharedIdentity,
                origin: .local,
                isRestrictedByScope: true,
                actualSecondsInWeek: 600,
                moveEventsInWeek: 3
            ),
            GoalTaskSnapshot(
                id: UUID(),
                reviewIdentity: sharedIdentity,
                origin: .local,
                isVisibleInCurrentScope: false,
                actualSecondsInWeek: 600,
                moveEventsInWeek: 4
            ),
            GoalTaskSnapshot(
                id: UUID(),
                reviewIdentity: sharedIdentity,
                origin: .local,
                isMissing: true,
                actualSecondsInWeek: 600,
                moveEventsInWeek: 5
            ),
            GoalTaskSnapshot(
                id: firstValidID,
                reviewIdentity: sharedIdentity,
                origin: .local,
                actualSecondsInWeek: 180,
                moveEventsInWeek: 2,
                workSessions: [[DateInterval(start: base, duration: 180)]]
            ),
            GoalTaskSnapshot(
                id: UUID(),
                reviewIdentity: sharedIdentity,
                origin: .local,
                actualSecondsInWeek: 240,
                moveEventsInWeek: 7,
                workSessions: [[DateInterval(start: base, duration: 240)]]
            ),
            GoalTaskSnapshot(
                id: otherValidID,
                reviewIdentity: otherIdentity,
                origin: .local,
                actualSecondsInWeek: 120,
                moveEventsInWeek: 1,
                workSessions: [[DateInterval(start: base.addingTimeInterval(600), duration: 120)]]
            )
        ]

        let links = [
            Self.makeLink(
                cycleID: cycle.id,
                goalID: goalA,
                taskID: firstValidID,
                reviewIdentity: sharedIdentity,
                linkedAt: week.start,
                unlinkedAt: week.endExclusive
            ),
            Self.makeLink(
                cycleID: cycle.id,
                goalID: goalB,
                taskID: otherValidID,
                reviewIdentity: otherIdentity,
                linkedAt: week.start,
                unlinkedAt: week.endExclusive
            ),
            Self.makeLink(
                cycleID: cycle.id,
                goalID: goalC,
                taskID: firstValidID,
                reviewIdentity: sharedIdentity,
                isPrimaryGoal: false,
                linkedAt: week.start,
                unlinkedAt: week.endExclusive
            )
        ]

        let effort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: week,
            tasks: tasks,
            links: links,
            now: week.endExclusive
        )
        #expect(effort.totalMinutes == 5)
        #expect(effort.minutesByGoal == [goalA: 3, goalB: 2])
        #expect(effort.moveEvents == 3)
    }

    @Test("主归属重叠报错且合法相接允许")
    func overlappingPrimaryLinksThrowWhileAdjacentLinksPass() throws {
        let weekStart = try Self.localMidnight(
            year: 2026,
            month: 6,
            day: 1,
            timeZoneID: Sample.utcTimeZoneID
        )
        let cycle = Self.makeCycle(
            timeZoneID: Sample.utcTimeZoneID,
            startWeekKey: Sample.standardStartWeekKey,
            activatedAt: weekStart
        )
        let windows = try GoalCycleCalendar.windows(for: cycle)
        let week = try #require(windows.first)
        let start = week.start
        let mid = start.addingTimeInterval(180)
        let end = start.addingTimeInterval(360)

        let goalA = UUID()
        let goalB = UUID()
        let goalC = UUID()
        let taskID = UUID()
        let task = GoalTaskSnapshot(
            id: taskID,
            actualSecondsInWeek: 360,
            workSessions: [[DateInterval(start: start, duration: 360)]]
        )

        let linkA = Self.makeLink(
            cycleID: cycle.id,
            goalID: goalA,
            taskID: taskID,
            reviewIdentity: taskID,
            linkedAt: start,
            unlinkedAt: mid
        )
        let adjacentB = Self.makeLink(
            cycleID: cycle.id,
            goalID: goalB,
            taskID: taskID,
            reviewIdentity: taskID,
            linkedAt: mid,
            unlinkedAt: end
        )
        let secondaryOverlap = Self.makeLink(
            cycleID: cycle.id,
            goalID: goalC,
            taskID: taskID,
            reviewIdentity: taskID,
            isPrimaryGoal: false,
            linkedAt: start,
            unlinkedAt: end
        )
        let otherCycleOverlap = Self.makeLink(
            cycleID: UUID(),
            goalID: goalC,
            taskID: taskID,
            reviewIdentity: taskID,
            linkedAt: start,
            unlinkedAt: end
        )

        let adjacentEffort = try GoalSettlementEngine.weeklyEffort(
            cycle: cycle,
            week: week,
            tasks: [task],
            links: [adjacentB, secondaryOverlap, otherCycleOverlap, linkA],
            now: week.endExclusive
        )
        #expect(adjacentEffort.totalMinutes == 6)
        #expect(adjacentEffort.minutesByGoal == [goalA: 3, goalB: 3])
        #expect(adjacentEffort.moveEvents == 0)

        let overlappingB = Self.makeLink(
            cycleID: cycle.id,
            goalID: goalB,
            taskID: taskID,
            reviewIdentity: taskID,
            linkedAt: mid.addingTimeInterval(-1),
            unlinkedAt: end
        )
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try GoalSettlementEngine.weeklyEffort(
                cycle: cycle,
                week: week,
                tasks: [task],
                links: [overlappingB, linkA],
                now: week.endExclusive
            )
        }

        let openA = Self.makeLink(
            cycleID: cycle.id,
            goalID: goalA,
            taskID: taskID,
            reviewIdentity: taskID,
            linkedAt: start
        )
        let openB = Self.makeLink(
            cycleID: cycle.id,
            goalID: goalB,
            taskID: taskID,
            reviewIdentity: taskID,
            linkedAt: start
        )
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try GoalSettlementEngine.weeklyEffort(
                cycle: cycle,
                week: week,
                tasks: [task],
                links: [openA, openB],
                now: week.endExclusive
            )
        }
    }
}
