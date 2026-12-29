import Foundation
import Testing
@testable import PaperIsle

@Suite("TodayPriorityRank")
struct TodayPriorityRankTests {
    private enum Fixture {
        static let year = 2026
        static let month = 6
        static let day = 15
        static let zeroHour = 0
        static let zeroMinute = 0
        static let morningHour = 9
        static let morningMinute = 5
        static let afternoonHour = 14
        static let afternoonMinute = 8
        static let lateHour = 18
        static let lateMinute = 45
        static let firstOrder = 1
        static let secondOrder = 2
        static let thirdOrder = 3
        static let idleThreshold = ActionRules.Limits.recent
        static let east = "Asia/Tokyo", west = "Asia/Shanghai"
        static let sunrise = "09:05", earlier = "08:05"
    }

    @Test("Orders all categories by priority and exposes expected reasons")
    func categoryPriorityAndReasons() throws {
        let nextTime = try makeLocalDate(hour: Fixture.morningHour, minute: Fixture.morningMinute)
        let idleDays = Fixture.idleThreshold

        let fallback = makeRank(order: Fixture.firstOrder)
        let running = makeRank(running: true, order: Fixture.firstOrder)
        let idle = makeRank(idleDays: idleDays, order: Fixture.firstOrder)
        let flagged = makeRank(flagged: true, order: Fixture.firstOrder)
        let nextSlot = makeRank(next: nextTime, order: Fixture.firstOrder)
        let dueToday = makeRank(dueToday: true, order: Fixture.firstOrder)
        let overdue = makeRank(overdue: true, order: Fixture.firstOrder)
        let active = makeRank(active: true, order: Fixture.firstOrder)

        let sorted = [fallback, idle, running, overdue, flagged, nextSlot, dueToday, active].sorted()
        #expect(sorted.map(\.reason) == [
            "当前时段",
            "已过截止",
            "今天截止",
            "09:05 开始",
            "已加旗标",
            "\(idleDays) 天未投入",
            "进行中",
            "今日待办"
        ])
    }

    @Test("Higher priority category wins when multiple flags are set")
    func overlappingFlagsUseHighestCategory() throws {
        let nextTime = try makeLocalDate(hour: Fixture.afternoonHour, minute: Fixture.afternoonMinute)
        let moreIdle = Fixture.idleThreshold + 3

        let activeOverdue = makeRank(overdue: true, active: true)
        let overdueDueToday = makeRank(overdue: true, dueToday: true)
        let dueTodayNext = makeRank(dueToday: true, next: nextTime)
        let nextFlagged = makeRank(next: nextTime, flagged: true)
        let flaggedIdle = makeRank(idleDays: moreIdle, flagged: true)
        let idleRunning = makeRank(idleDays: moreIdle, running: true)

        #expect(activeOverdue.reason == "当前时段")
        #expect(overdueDueToday.reason == "已过截止")
        #expect(dueTodayNext.reason == "今天截止")
        #expect(nextFlagged.reason == "14:08 开始")
        #expect(flaggedIdle.reason == "已加旗标")
        #expect(idleRunning.reason == "\(moreIdle) 天未投入")
    }

    @Test("Pinned items precede unpinned items while keeping concrete reasons")
    func pinnedPrecedenceAndConcreteReason() {
        let pinnedFallback = makeRank(pinned: true, order: Fixture.secondOrder)
        let pinnedFlagged = makeRank(pinned: true, flagged: true, order: Fixture.firstOrder)
        let unpinnedActive = makeRank(pinned: false, active: true, order: Fixture.firstOrder)

        #expect(pinnedFallback.reason == "今日待办")
        #expect(pinnedFlagged.reason == "已加旗标")

        let sorted = [unpinnedActive, pinnedFallback, pinnedFlagged].sorted()
        #expect(sorted == [pinnedFlagged, pinnedFallback, unpinnedActive])
    }

    @Test("Overdue and dueToday sort by deadline ascending with nil last and order tie-breaker")
    func deadlineOrderingAndNilLast() throws {
        let earlier = try makeLocalDate(hour: Fixture.morningHour, minute: Fixture.morningMinute)
        let later = try makeLocalDate(hour: Fixture.afternoonHour, minute: Fixture.afternoonMinute)

        let overdueNilLater = makeRank(overdue: true, deadline: nil, order: Fixture.secondOrder)
        let overdueNilEarlier = makeRank(overdue: true, deadline: nil, order: Fixture.firstOrder)
        let overdueLater = makeRank(overdue: true, deadline: later, order: Fixture.firstOrder)
        let overdueEarlierSecond = makeRank(overdue: true, deadline: earlier, order: Fixture.secondOrder)
        let overdueEarlierFirst = makeRank(overdue: true, deadline: earlier, order: Fixture.firstOrder)

        let sortedOverdue = [
            overdueNilLater,
            overdueLater,
            overdueEarlierSecond,
            overdueNilEarlier,
            overdueEarlierFirst
        ].sorted()
        #expect(sortedOverdue == [
            overdueEarlierFirst,
            overdueEarlierSecond,
            overdueLater,
            overdueNilEarlier,
            overdueNilLater
        ])

        let dueNil = makeRank(dueToday: true, deadline: nil, order: Fixture.firstOrder)
        let dueLater = makeRank(dueToday: true, deadline: later, order: Fixture.firstOrder)
        let dueEarlier = makeRank(dueToday: true, deadline: earlier, order: Fixture.secondOrder)
        #expect([dueNil, dueLater, dueEarlier].sorted() == [dueEarlier, dueLater, dueNil])
    }

    @Test("Next slots format in local 24-hour HH:mm and sort ascending")
    func nextSlotFormattingAndOrder() throws {
        let midnight = try makeLocalDate(hour: Fixture.zeroHour, minute: Fixture.zeroMinute)
        let afternoon = try makeLocalDate(hour: Fixture.afternoonHour, minute: Fixture.afternoonMinute)
        let evening = try makeLocalDate(hour: Fixture.lateHour, minute: Fixture.lateMinute)

        let midnightRank = makeRank(next: midnight, order: Fixture.secondOrder)
        let afternoonSecond = makeRank(next: afternoon, order: Fixture.secondOrder)
        let afternoonFirst = makeRank(next: afternoon, order: Fixture.firstOrder)
        let eveningRank = makeRank(next: evening, order: Fixture.firstOrder)

        #expect(midnightRank.reason == "00:00 开始")
        #expect(afternoonFirst.reason == "14:08 开始")
        #expect(eveningRank.reason == "18:45 开始")

        let sorted = [eveningRank, afternoonSecond, midnightRank, afternoonFirst].sorted()
        #expect(sorted == [midnightRank, afternoonFirst, afternoonSecond, eveningRank])
    }

    @Test("Idle threshold excludes days below limit and sorts descending above limit")
    func idleThresholdAndDescendingOrder() {
        let belowThreshold = makeRank(idleDays: Fixture.idleThreshold - 1, running: true, order: Fixture.firstOrder)
        let zeroIdle = makeRank(idleDays: 0, order: Fixture.firstOrder)
        let negativeIdle = makeRank(idleDays: -1, order: Fixture.secondOrder)
        let atThresholdSecond = makeRank(idleDays: Fixture.idleThreshold, order: Fixture.secondOrder)
        let atThresholdFirst = makeRank(idleDays: Fixture.idleThreshold, order: Fixture.firstOrder)
        let higherIdle = makeRank(idleDays: Fixture.idleThreshold + 5, order: Fixture.thirdOrder)

        #expect(belowThreshold.reason == "进行中")
        #expect(zeroIdle.reason == "今日待办")
        #expect(negativeIdle.reason == "今日待办")
        #expect(atThresholdFirst.reason == "\(Fixture.idleThreshold) 天未投入")

        let sorted = [negativeIdle, atThresholdSecond, belowThreshold, higherIdle, zeroIdle, atThresholdFirst].sorted()
        #expect(sorted == [higherIdle, atThresholdFirst, atThresholdSecond, belowThreshold, zeroIdle, negativeIdle])
    }

    @Test("Handles Int.min, Int.max, distant dates, and equality consistency")
    func extremeBoundsAndEqualityConsistency() {
        let minOrder = makeRank(active: true, order: Int.min)
        let zeroOrder = makeRank(active: true, order: 0)
        let maxOrder = makeRank(active: true, order: Int.max)
        #expect([maxOrder, minOrder, zeroOrder].sorted() == [minOrder, zeroOrder, maxOrder])

        let minIdleFallback = makeRank(idleDays: Int.min, order: Fixture.firstOrder)
        #expect(minIdleFallback.reason == "今日待办")

        let maxIdle = makeRank(idleDays: Int.max, order: Fixture.secondOrder)
        let recentIdle = makeRank(idleDays: Fixture.idleThreshold, order: Fixture.firstOrder)
        #expect(maxIdle.reason == "\(Int.max) 天未投入")
        #expect([recentIdle, maxIdle].sorted() == [maxIdle, recentIdle])

        let pastOverdue = makeRank(overdue: true, deadline: .distantPast, order: Fixture.firstOrder)
        let futureOverdue = makeRank(overdue: true, deadline: .distantFuture, order: Fixture.firstOrder)
        #expect(pastOverdue < futureOverdue)

        let activeWithExtraFlags = makeRank(
            overdue: true,
            active: true,
            dueToday: true,
            deadline: .distantPast,
            idleDays: Int.max,
            flagged: true,
            running: true,
            order: Fixture.firstOrder
        )
        let activeMinimal = makeRank(active: true, order: Fixture.firstOrder)
        #expect(!(activeWithExtraFlags < activeMinimal))
        #expect(!(activeMinimal < activeWithExtraFlags))
        #expect(activeWithExtraFlags == activeMinimal)
        #expect(!(activeMinimal < activeMinimal))
    }

    @Test("相同时限重要任务在前，手选、当前时段、逾期和更早时刻优先")
    func importantWithDeadlines() throws {
        let early = try makeLocalDate(hour: Fixture.morningHour, minute: Fixture.morningMinute)
        let late = try makeLocalDate(hour: Fixture.lateHour, minute: Fixture.lateMinute)
        let second = makeRank(order: Fixture.secondOrder, quadrant: .q2)
        let important = makeRank(order: Fixture.thirdOrder, quadrant: .q1)
        let flagged = makeRank(flagged: true)
        let pinned = makeRank(pinned: true)
        let active = makeRank(active: true)
        let overdue = makeRank(overdue: true, deadline: early)
        let earlyDue = makeRank(dueToday: true, deadline: early)
        let lateDue = makeRank(dueToday: true, deadline: late, quadrant: .q1)
        let earlySlot = makeRank(next: early)
        let lateSlot = makeRank(next: late, quadrant: .q1)
        let sequence = [pinned, active, overdue, earlyDue, lateDue, earlySlot, lateSlot, important, second, flagged]
        #expect(sequence.reversed().sorted() == sequence)
        #expect(important.reason == PlanQuadrant.q1.title)
        #expect(second.reason == PlanQuadrant.q2.title)
        #expect(makeRank(next: early, quadrant: .q2) < earlySlot)
    }

    @Test("不同空置天数、未知天数和同一时限的偏序符合传递性")
    func transitive() {
        let ranks = [makeRank(), makeRank(idleDays: .zero), makeRank(idleDays: Fixture.idleThreshold),
                     makeRank(idleDays: Int.max), makeRank(running: true), makeRank(flagged: true),
                     makeRank(quadrant: .q1), makeRank(idleDays: Int.max, quadrant: .q2),
                     makeRank(dueToday: true, deadline: .distantFuture), makeRank(dueToday: true)]
        for a in ranks {
            for b in ranks {
                #expect((a == b) == (!(a < b) && !(b < a)))
                for c in ranks where a < b && b < c { #expect(a < c) }
            }
        }
    }

    @Test("切换时区立即使用新时区显示下个时段，不沿用缓存时钟")
    func localTimeAcrossZones() throws {
        let east = try #require(TimeZone(identifier: Fixture.east))
        let west = try #require(TimeZone(identifier: Fixture.west))
        var calendar = PlanPolicy.calendar
        calendar.timeZone = east
        let start = try #require(calendar.date(from: DateComponents(year: Fixture.year, month: Fixture.month,
            day: Fixture.day, hour: Fixture.morningHour, minute: Fixture.morningMinute)))
        #expect(makeRank(next: start, zone: east).reason.hasPrefix(Fixture.sunrise))
        #expect(makeRank(next: start, zone: west).reason.hasPrefix(Fixture.earlier))
        #expect(makeRank(next: start, zone: east).reason.hasPrefix(Fixture.sunrise))
    }

    private func makeLocalDate(hour: Int, minute: Int) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let components = DateComponents(
            year: Fixture.year,
            month: Fixture.month,
            day: Fixture.day,
            hour: hour,
            minute: minute
        )
        return try #require(calendar.date(from: components))
    }

    private func makeRank(
        pinned: Bool = false,
        overdue: Bool = false,
        active: Bool = false,
        dueToday: Bool = false,
        deadline: Date? = nil,
        next: Date? = nil,
        idleDays: Int? = nil,
        flagged: Bool = false,
        running: Bool = false,
        order: Int = .zero,
        quadrant: PlanQuadrant? = nil,
        zone: TimeZone = .current
    ) -> TodayPriorityRank {
        TodayPriorityRank(
            pinned: pinned,
            overdue: overdue,
            active: active,
            dueToday: dueToday,
            deadline: deadline,
            next: next,
            idleDays: idleDays,
            flagged: flagged,
            running: running,
            order: order,
            grade: quadrant.map { TodayPriorityRank.Grade(quadrant: $0) },
            zone: zone
        )
    }
}
