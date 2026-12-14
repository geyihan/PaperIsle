import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图自然日刻度与可见范围")
struct GanttPeriodTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let prior = -1, wednesday = 2
        static let zone = "America/Los_Angeles"
        static let leapYear = 2024, shortYear = 2025
        static let dayCount = 14, weekCount = 8, monthCount = 6
        static let shortFebruary = 28, leapFebruary = 29
        static let spring = DateComponents(year: 2026, month: 3, day: 8)
        static let autumn = DateComponents(year: 2026, month: 11, day: 1)
        static let tolerance = 1e-12
        static let badDate = Date(timeIntervalSinceReferenceDate: .nan)
    }
    private typealias S = Sample

    private func date(_ offset: Int) throws -> Date {
        let start = try WeekPolicy.decode(S.monday)
        return try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: start))
    }

    @Test func dayScaleIncludesTwoCivilWeeksAcrossYears() throws {
        let focus = try date(S.wednesday)
        let page = try GanttPeriod(focus: focus, zoom: .day, now: focus)
        #expect(try page.interval.start == date(.zero))
        #expect(try page.interval.end == date(S.dayCount))
        #expect(page.ticks.count == S.dayCount && page.dayBands.count == S.dayCount)
        #expect(page.ticks.map(\.weekend) == page.dayBands.map(\.weekend))
        #expect(page.ticks.filter(\.weekend).count == 4)
        #expect(page.ticks.filter(\.today).map(\.label) == ["30"])
        #expect(page.ticks.first?.detail == "周一" && page.ticks.last?.detail == "周日")
        #expect(page.title.contains("2026") && page.title.contains("2027"))
        #expect(try page.shifted(by: WeekPolicy.next) == date(S.wednesday + S.dayCount))
        #expect(try page.shifted(by: WeekPolicy.prior) == date(S.wednesday - S.dayCount))
    }

    @Test func weekScaleStartsOnMondayAndKeepsRelativeWeekday() throws {
        let focus = try date(S.wednesday)
        let page = try GanttPeriod(focus: focus, zoom: .week, now: focus)
        #expect(try page.interval.start == date(.zero))
        #expect(page.ticks.count == S.weekCount)
        #expect(page.dayBands.count == S.weekCount * PlanPolicy.weekDays)
        #expect(page.ticks.first?.label == "12/28" && page.ticks.first?.detail == "至1/3")
        #expect(page.ticks.filter(\.today).count == 1 && page.ticks.filter(\.weekend).isEmpty)
        let next = try #require(page.shifted(by: WeekPolicy.next))
        let second = try GanttPeriod(focus: next, zoom: .week, now: focus)
        #expect(second.interval.start == page.interval.end)
        #expect(second.shifted(by: WeekPolicy.prior) == focus)
        #expect(second.ticks.filter(\.today).isEmpty)
    }

    @Test func halfYearGivesFebruaryItsActualProportion() throws {
        for (year, count) in [(S.leapYear, S.leapFebruary), (S.shortYear, S.shortFebruary)] {
            let calendar = PlanPolicy.calendar
            let focus = try #require(calendar.date(from: DateComponents(year: year, month: 2, day: count)))
            let half = try GanttPeriod(focus: focus, zoom: .month, now: focus)
            #expect(half.ticks.count == S.monthCount)
            #expect(half.ticks.first?.label == "1 月" && half.ticks.last?.label == "6 月")
            let february = try #require(half.ticks.filter(\.today).first)
            #expect(february.label == "2 月")
            #expect(abs((february.end - february.start) * Double(half.dayBands.count) - Double(count)) < S.tolerance)
            #expect(half.ticks.first?.start == 0 && half.ticks.last?.end == 1)
            for (left, right) in zip(half.ticks, half.ticks.dropFirst()) { #expect(left.end == right.start) }
            let shifted = try #require(half.shifted(by: WeekPolicy.next))
            let next = try GanttPeriod(focus: shifted, zoom: .month, now: focus)
            #expect(next.interval.start == half.interval.end)
            #expect(next.ticks.first?.label == "7 月" && next.ticks.last?.label == "12 月")
            #expect(next.shifted(by: WeekPolicy.prior) == focus)
        }
    }

    @Test func equalDisplayWidthsAcrossBothDaylightSavingTransitions() throws {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = try #require(TimeZone(identifier: S.zone))
        for civil in [S.spring, S.autumn] {
            let focus = try #require(calendar.date(from: civil))
            let page = try GanttPeriod(focus: focus, zoom: .day, now: focus, timeZone: calendar.timeZone)
            let next = try #require(calendar.date(byAdding: .day, value: 1, to: focus))
            #expect(calendar.timeZone.secondsFromGMT(for: focus) != calendar.timeZone.secondsFromGMT(for: next))
            let left = try #require(page.position(of: focus))
            let right = try #require(page.position(of: next))
            #expect(abs(right - left - 1 / Double(S.dayCount)) < S.tolerance)
            #expect(page.position(of: next.addingTimeInterval(-1)) == left)
            #expect(page.ticks.filter(\.today).first?.detail == "周日")
        }
    }

    @Test func pointsHideOutsideButIntersectingBarsClipToViewport() throws {
        let page = try GanttPeriod(focus: WeekPolicy.decode(S.monday), zoom: .day)
        let before = try date(S.prior), last = try date(S.dayCount - 1)
        let first = page.interval.start, after = page.interval.end
        let band = try #require(page.dayBands.first)
        #expect(page.position(of: before) == nil && page.position(of: after) == nil)
        #expect(page.position(of: first) == band.end / 2)
        #expect(page.span(from: first, to: first) == (band.start..<band.end))
        #expect(page.span(from: before, to: first) == (band.start..<band.end))
        #expect(page.span(from: before, to: after) == (0..<1))
        #expect(page.span(from: last, to: after)?.upperBound == 1)
        #expect(page.span(from: after, to: after) == nil)
        #expect(page.span(from: before, to: before) == nil)
        #expect(page.span(from: last, to: first) == nil)
        #expect(page.span(from: S.badDate, to: after) == nil)
        #expect(page.span(from: first, to: .distantFuture) == nil)
    }

    @Test func invalidDatesAndUnsafeShiftsFailBeforeCalendarArithmetic() throws {
        for invalid in [S.badDate, Date.distantFuture, Date.distantPast] {
            #expect(throws: Problem.self) { try GanttPeriod(focus: invalid, zoom: .month) }
            #expect(throws: Problem.self) { try GanttPeriod(focus: .now, zoom: .day, now: invalid) }
        }
        for zoom in GanttZoom.allCases {
            let first = try GanttPeriod(focus: PlanPolicy.earliest, zoom: zoom)
            let last = try GanttPeriod(focus: PlanPolicy.latest, zoom: zoom)
            #expect(first.shifted(by: WeekPolicy.prior) == nil)
            #expect(last.shifted(by: WeekPolicy.next) == nil)
            #expect(last.position(of: PlanPolicy.latest) != nil)
            #expect(last.position(of: S.badDate) == nil)
            #expect(first.shifted(by: .max) == nil && last.shifted(by: .min) == nil)
        }
    }
}
