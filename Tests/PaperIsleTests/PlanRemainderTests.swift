import Foundation
import Testing
@testable import PaperIsle

@Suite("分段排期与实际用时")
struct PlanRemainderTests {
    private enum F {
        static let title = "练习", monday = "2026-06-08"
        static let hour = PlanClock.minutesPerHour, half = hour / 2
        static let estimate = 180, spent = 40, remaining = 140, middle = 80, quarter = 15
        static let afternoonMinutes = 25, pinnedMinutes = 45, earlyGap = 50, laterGap = 115
        static let ninety = 90, hundred = 100, seventy = 70
        static let invalid = -1, second: TimeInterval = 1
        static let morning = PlanClock(hour: 10, minute: .zero)
        static let next = PlanClock(hour: morning.hour, minute: half)
        static let afternoon = PlanClock(hour: 13, minute: .zero)
    }

    private let first: Date, second: Date, third: Date, before: Date
    init() throws {
        let calendar = PlanPolicy.calendar
        let monday = try WeekPolicy.decode(F.monday)
        let sunday = try #require(calendar.date(byAdding: .day, value: WeekPolicy.prior, to: monday))
        let day = try #require(calendar.date(byAdding: .day, value: WeekPolicy.prior, to: sunday))
        first = day
        second = sunday
        third = monday
        before = try #require(F.morning.exactDate(on: day)).addingTimeInterval(-F.second)
    }

    private func task(_ parts: [PlanSchedulePart], estimate: Int? = F.estimate, spent: Int = F.spent) throws -> PlanItem {
        var item = PlanItem(title: F.title, estimatedMinutes: estimate, actualMinutes: spent)
        try item.setScheduleParts(parts)
        return item
    }

    private var reservation: PlanSchedulePart { .init(day: first, clock: F.morning, minutes: F.hour) }

    @Test func crossWeekThreePartsHistoryNotDoubleCounted() throws {
        let item = try task([.init(day: first, clock: F.morning, minutes: F.spent),
                             .init(day: second, clock: F.morning, minutes: F.middle),
                             .init(day: third, clock: F.morning, minutes: F.hour, schedulePinned: true)])
        let result = try PlanRemainder(item: item, now: #require(F.next.exactDate(on: second)))
        #expect(result.actualSeconds == F.spent * PlanWorkPolicy.secondsPerMinute)
        #expect(result.remainingMinutes == F.remaining)
        #expect(result.futureMinutes == F.hour)
        #expect(result.gapMinutes == F.middle && result.active)
    }

    @Test func firstPartMappingNotDoubleCounted() throws {
        let item = try task([reservation, .init(day: second, clock: F.morning, minutes: F.half)])
        let result = try PlanRemainder(item: item, now: before)
        #expect(result.futureMinutes == F.ninety && result.remainingMinutes == F.remaining)
        #expect(result.gapMinutes == F.earlyGap && !result.active)
    }

    @Test func sameDayMultiplePartsAndPinnedPart() throws {
        let item = try task([.init(day: first, clock: F.morning, minutes: F.half),
                             .init(day: first, clock: F.next, minutes: F.pinnedMinutes, schedulePinned: true),
                             .init(day: first, clock: F.afternoon, minutes: F.afternoonMinutes)])
        let start = try #require(F.next.exactDate(on: first))
        let during = start.addingTimeInterval(-TimeInterval(F.quarter * PlanWorkPolicy.secondsPerMinute))
        let a = try PlanRemainder(item: item, now: during)
        let b = try PlanRemainder(item: item, now: start)
        #expect(a.active && b.active)
        #expect(a.remainingMinutes == F.remaining && b.remainingMinutes == F.remaining)
        #expect(a.futureMinutes == F.seventy && a.gapMinutes == F.seventy)
        #expect(b.futureMinutes == F.afternoonMinutes && b.gapMinutes == F.laterGap)
    }

    @Test func startAndEndBoundaries() throws {
        let item = try task([reservation])
        let span = try reservation.interval(calendar: PlanPolicy.calendar)
        let early = try PlanRemainder(item: item, now: before)
        #expect(early.futureMinutes == F.hour && !early.active && early.firstBoundary == span.start)
        for now in [span.start, span.start.addingTimeInterval(F.second)] {
            let current = try PlanRemainder(item: item, now: now)
            #expect(current.futureMinutes == .zero && current.active && current.firstBoundary == span.end)
        }
        for now in [span.end, span.end.addingTimeInterval(F.second)] {
            let past = try PlanRemainder(item: item, now: now)
            #expect(past.futureMinutes == .zero && !past.active && past.firstBoundary == nil)
        }
    }

    @Test func missingEstimateReturnsNilRemainingAndGap() throws {
        let result = try PlanRemainder(item: task([reservation], estimate: nil), now: before)
        #expect(result.actualSeconds == F.spent * PlanWorkPolicy.secondsPerMinute)
        #expect(result.futureMinutes == F.hour && !result.active)
        #expect(result.remainingMinutes == nil && result.gapMinutes == nil)
    }

    @Test func metEstimateOverEstimateAndOverScheduledClampToZero() throws {
        for spent in [F.hour, F.ninety] {
            let item = try task([reservation], estimate: F.hour, spent: spent)
            let result = try PlanRemainder(item: item, now: before)
            #expect(result.remainingMinutes == .zero && result.gapMinutes == .zero)
            #expect(result.actualSeconds == spent * PlanWorkPolicy.secondsPerMinute)
            #expect(result.futureMinutes == F.hour)
        }
        let item = try task([.init(day: first, clock: F.morning, minutes: F.ninety)], estimate: F.hundred)
        let result = try PlanRemainder(item: item, now: before)
        #expect(result.remainingMinutes == F.hour && result.futureMinutes == F.ninety && result.gapMinutes == .zero)
    }

    @Test func emptyPartsAndRepeatedProjection() throws {
        let item = PlanItem(title: F.title, estimatedMinutes: F.estimate, actualMinutes: F.spent)
        let result = try PlanRemainder(item: item, now: before)
        #expect(try result == PlanRemainder(item: item, now: before, calendar: PlanPolicy.calendar))
        #expect(try result == PlanRemainder(item: item, now: before))
        #expect(result.futureMinutes == .zero && !result.active)
        #expect(result.remainingMinutes == F.remaining && result.gapMinutes == F.remaining)
    }

    @Test func malformedInputs() throws {
        let valid = try task([reservation])
        #expect(throws: (any Error).self) {
            try PlanRemainder(item: valid, now: Date(timeIntervalSince1970: .nan))
        }
        // The public setter sorts and validates. Inject corrupt archive values directly.
        var reversed = valid, overlapping = valid
        reversed.planned = second
        reversed.scheduleParts?.insert(.init(day: second, clock: F.morning, minutes: F.half), at: .zero)
        overlapping.scheduleParts?.append(.init(day: first, clock: F.next, minutes: F.half))
        for item in [PlanItem(title: F.title, estimatedMinutes: F.invalid, actualMinutes: .zero),
                     PlanItem(title: F.title, estimatedMinutes: F.hour, actualMinutes: F.invalid),
                     overlapping, reversed] {
            #expect(throws: (any Error).self) { try PlanRemainder(item: item, now: before) }
        }
    }
}
