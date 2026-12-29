import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("今日空档按完整分钟与容量裁切")
struct TodayOpenWindowsTests {
    private static let baseSeconds: TimeInterval = 788_947_200
    private static let minute = GanttSlotPlan.secondsPerMinute
    private static let shortGapMinutes = 20
    private static let mediumGapMinutes = 30
    private static let longGapMinutes = 60
    private static let sharedBudgetMinutes = 35
    private static let midMinuteSeconds: TimeInterval = 15
    private static let lateMinuteSeconds: TimeInterval = 45
    private static let partialSecond: TimeInterval = 0.5
    private static let oneSecond: TimeInterval = 1
    private static let excessDayCount = 2
    private static let oneMinute = 1, startOffset = 5, nowOffset = 10, laterOffset = 25
    private static let busyOffset = 40, lastOffset = 50, eveningOffset = 90
    private static let extraGaps = 2, pair = 2

    private static func date(minutes: Int, seconds: TimeInterval = .zero) -> Date {
        Date(timeIntervalSinceReferenceDate: baseSeconds + TimeInterval(minutes) * minute + seconds)
    }

    private static func gap(
        startMinutes: Int,
        startSeconds: TimeInterval = .zero,
        endMinutes: Int,
        endSeconds: TimeInterval = .zero
    ) -> DateInterval {
        DateInterval(
            start: date(minutes: startMinutes, seconds: startSeconds),
            end: date(minutes: endMinutes, seconds: endSeconds)
        )
    }

    @Test func emptyDaysReturnsNoWindows() throws {
        let result = try TodayOpenWindows(days: [], now: Self.date(minutes: .zero))
        #expect(result.windows.isEmpty)
    }

    @Test func emptyGapsNeverConvertBudgetIntoWindow() throws {
        let day = GanttSlotPlan.Day(gaps: [], availableMinutes: Self.longGapMinutes)
        let result = try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        #expect(result.windows.isEmpty)
    }

    @Test func zeroBudgetReturnsNoWindows() throws {
        let day = GanttSlotPlan.Day(
            gaps: [Self.gap(startMinutes: .zero, endMinutes: Self.mediumGapMinutes)],
            availableMinutes: .zero
        )
        let result = try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        #expect(result.windows.isEmpty)
    }

    @Test func clipsStartUpAndEndDownWithoutFractionalMinutes() throws {
        let now = Self.date(minutes: Self.nowOffset, seconds: Self.midMinuteSeconds)
        let day = GanttSlotPlan.Day(
            gaps: [
                Self.gap(startMinutes: Self.startOffset, endMinutes: Self.shortGapMinutes, endSeconds: Self.lateMinuteSeconds),
                Self.gap(startMinutes: Self.laterOffset, startSeconds: Self.partialSecond, endMinutes: Self.sharedBudgetMinutes, endSeconds: Self.midMinuteSeconds)
            ],
            availableMinutes: Self.longGapMinutes
        )

        let result = try TodayOpenWindows(days: [day], now: now)
        #expect(result.windows == [
            Self.gap(startMinutes: Self.nowOffset + Self.oneMinute, endMinutes: Self.shortGapMinutes),
            Self.gap(startMinutes: Self.laterOffset + Self.oneMinute, endMinutes: Self.sharedBudgetMinutes)
        ])
    }

    @Test func exactMinuteNowPreservesStartBoundary() throws {
        let now = Self.date(minutes: .zero)
        let day = GanttSlotPlan.Day(
            gaps: [Self.gap(startMinutes: .zero, endMinutes: Self.mediumGapMinutes)],
            availableMinutes: Self.mediumGapMinutes
        )

        let result = try TodayOpenWindows(days: [day], now: now)
        #expect(result.windows == [Self.gap(startMinutes: .zero, endMinutes: Self.mediumGapMinutes)])
    }

    @Test func skipsPastAndSubMinuteGapsWithoutConsumingBudget() throws {
        let now = Self.date(minutes: Self.mediumGapMinutes, seconds: Self.midMinuteSeconds)
        let day = GanttSlotPlan.Day(
            gaps: [
                Self.gap(startMinutes: .zero, endMinutes: Self.shortGapMinutes),
                Self.gap(startMinutes: Self.mediumGapMinutes, endMinutes: Self.mediumGapMinutes + Self.oneMinute, endSeconds: Self.midMinuteSeconds),
                Self.gap(startMinutes: Self.busyOffset, startSeconds: Self.partialSecond, endMinutes: Self.busyOffset + Self.oneMinute, endSeconds: Self.lateMinuteSeconds),
                Self.gap(startMinutes: Self.lastOffset, endMinutes: Self.lastOffset + Self.shortGapMinutes)
            ],
            availableMinutes: Self.shortGapMinutes
        )

        let result = try TodayOpenWindows(days: [day], now: now)
        #expect(result.windows == [Self.gap(startMinutes: Self.lastOffset, endMinutes: Self.lastOffset + Self.shortGapMinutes)])
    }

    @Test func consumesSharedBudgetOnceAcrossWindows() throws {
        let day = GanttSlotPlan.Day(
            gaps: [
                Self.gap(startMinutes: .zero, endMinutes: Self.shortGapMinutes),
                Self.gap(startMinutes: Self.mediumGapMinutes, endMinutes: Self.mediumGapMinutes + Self.mediumGapMinutes),
                Self.gap(startMinutes: Self.eveningOffset, endMinutes: Self.eveningOffset + Self.longGapMinutes)
            ],
            availableMinutes: Self.sharedBudgetMinutes
        )

        let result = try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        let remaining = Self.sharedBudgetMinutes - Self.shortGapMinutes
        #expect(result.windows == [
            Self.gap(startMinutes: .zero, endMinutes: Self.shortGapMinutes),
            Self.gap(startMinutes: Self.mediumGapMinutes, endMinutes: Self.mediumGapMinutes + remaining)
        ])
    }

    @Test func limitsResultCountToGanttSlotPlanResultLimit() throws {
        let step = Self.shortGapMinutes + Self.nowOffset
        let totalGaps = GanttSlotPlan.resultLimit + Self.extraGaps
        let gaps = (Int.zero..<totalGaps).map { index in
            let start = index * step
            return Self.gap(startMinutes: start, endMinutes: start + Self.shortGapMinutes)
        }
        let day = GanttSlotPlan.Day(gaps: gaps, availableMinutes: totalGaps * Self.shortGapMinutes)

        let result = try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        #expect(result.windows == Array(gaps.prefix(GanttSlotPlan.resultLimit)))
        let timeline = try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero), scope: .timeline)
        #expect(timeline.windows == gaps)
    }

    @Test func acceptsTouchingHalfOpenGaps() throws {
        let day = GanttSlotPlan.Day(
            gaps: [
                Self.gap(startMinutes: .zero, endMinutes: Self.shortGapMinutes),
                Self.gap(startMinutes: Self.shortGapMinutes, endMinutes: Self.shortGapMinutes * Self.pair)
            ],
            availableMinutes: Self.shortGapMinutes * Self.pair
        )

        let result = try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        #expect(result.windows == day.gaps)
    }

    @Test func handlesIntMaxBudgetSafely() throws {
        let day = GanttSlotPlan.Day(
            gaps: [Self.gap(startMinutes: .zero, endMinutes: Self.mediumGapMinutes)],
            availableMinutes: Int.max
        )

        let result = try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        #expect(result.windows == [Self.gap(startMinutes: .zero, endMinutes: Self.mediumGapMinutes)])
    }

    @Test func rejectsMultipleDays() {
        let emptyDay = GanttSlotPlan.Day(gaps: [], availableMinutes: .zero)
        let days = Array(repeating: emptyDay, count: Self.excessDayCount)
        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: days, now: Self.date(minutes: .zero))
        }
    }

    @Test(arguments: [-1, Int.min])
    func rejectsNegativeBudget(minutes: Int) {
        let day = GanttSlotPlan.Day(gaps: [], availableMinutes: minutes)
        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        }
    }

    @Test func rejectsExcessiveGapCount() {
        let sample = Self.gap(startMinutes: .zero, endMinutes: Self.shortGapMinutes)
        let day = GanttSlotPlan.Day(
            gaps: Array(repeating: sample, count: GanttSlotPlan.maxEvents + Self.extraGaps),
            availableMinutes: Self.shortGapMinutes
        )
        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        }
    }

    @Test func rejectsZeroLengthGap() {
        let day = GanttSlotPlan.Day(
            gaps: [Self.gap(startMinutes: Self.nowOffset, endMinutes: Self.nowOffset)],
            availableMinutes: Self.shortGapMinutes
        )
        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [day], now: Self.date(minutes: .zero))
        }
    }

    @Test func rejectsOutOfOrderAndOverlappingGaps() {
        let outOfOrder = GanttSlotPlan.Day(
            gaps: [
                Self.gap(startMinutes: Self.mediumGapMinutes, endMinutes: Self.lastOffset),
                Self.gap(startMinutes: .zero, endMinutes: Self.shortGapMinutes)
            ],
            availableMinutes: Self.longGapMinutes
        )
        let overlapping = GanttSlotPlan.Day(
            gaps: [
                Self.gap(startMinutes: .zero, endMinutes: Self.shortGapMinutes),
                Self.gap(startMinutes: Self.shortGapMinutes, startSeconds: -Self.oneSecond, endMinutes: Self.busyOffset)
            ],
            availableMinutes: Self.longGapMinutes
        )

        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [outOfOrder], now: Self.date(minutes: .zero))
        }
        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [overlapping], now: Self.date(minutes: .zero))
        }
    }

    @Test func validatesRemainingGapsAfterLimitOrBudgetExhausted() {
        let step = Self.shortGapMinutes + Self.nowOffset
        var gaps = (Int.zero..<GanttSlotPlan.resultLimit).map { index in
            let start = index * step
            return Self.gap(startMinutes: start, endMinutes: start + Self.shortGapMinutes)
        }
        let invalidStart = GanttSlotPlan.resultLimit * step
        gaps.append(Self.gap(startMinutes: invalidStart, endMinutes: invalidStart))

        let afterLimit = GanttSlotPlan.Day(
            gaps: gaps,
            availableMinutes: GanttSlotPlan.resultLimit * Self.shortGapMinutes
        )
        let afterBudget = GanttSlotPlan.Day(
            gaps: [
                Self.gap(startMinutes: .zero, endMinutes: Self.shortGapMinutes),
                Self.gap(startMinutes: Self.mediumGapMinutes, endMinutes: Self.mediumGapMinutes)
            ],
            availableMinutes: Self.shortGapMinutes
        )

        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [afterLimit], now: Self.date(minutes: .zero))
        }
        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [afterBudget], now: Self.date(minutes: .zero))
        }
    }

    @Test(arguments: [Double.nan, Double.infinity, -Double.infinity])
    func rejectsInvalidNowEvenWithEmptyDays(raw: TimeInterval) {
        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [], now: Date(timeIntervalSinceReferenceDate: raw))
        }
    }

    @Test func rejectsInfiniteGapDates() {
        let validStart = Self.date(minutes: .zero)
        let validEnd = Self.date(minutes: Self.shortGapMinutes)
        let badStart = GanttSlotPlan.Day(
            gaps: [DateInterval(start: Date(timeIntervalSinceReferenceDate: -.infinity), end: validEnd)],
            availableMinutes: Self.shortGapMinutes
        )
        let badEnd = GanttSlotPlan.Day(
            gaps: [DateInterval(start: validStart, end: Date(timeIntervalSinceReferenceDate: .infinity))],
            availableMinutes: Self.shortGapMinutes
        )

        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [badStart], now: validStart)
        }
        #expect(throws: Problem.self) {
            try TodayOpenWindows(days: [badEnd], now: validStart)
        }
    }
}
