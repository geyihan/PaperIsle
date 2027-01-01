import Foundation
import IsleCore
@testable import PaperIsle
import Testing

@Suite("本机重复任务的日期规则")
struct LocalRepeatTests {
    private enum Sample {
        static let utc = "UTC", tokyo = "Asia/Tokyo", newYork = "America/New_York", apia = "Pacific/Apia"
        static let secondsPerHour: TimeInterval = 3600
    }
    private func makeCalendar(identifier: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: identifier))
        return calendar
    }

    private func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        hour: Int = 0,
        minute: Int = 0,
        calendar: Calendar
    ) throws -> Date {
        var components = DateComponents()
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return try #require(calendar.date(from: components))
    }

    private func makeJSON(
        seriesID: UUID = UUID(),
        occurrence: Int = LocalRepeat.first,
        frequency: String,
        interval: Int = LocalRepeat.intervalRange.lowerBound,
        anchorDay: Int? = nil,
        skipped: Bool = false
    ) -> Data {
        let anchorField = anchorDay.map { ",\"anchorDay\":\($0)" } ?? ""
        let json = "{\"seriesID\":\"\(seriesID.uuidString)\",\"occurrence\":\(occurrence),\"frequency\":\"\(frequency)\",\"interval\":\(interval)\(anchorField),\"skipped\":\(skipped)}"
        return Data(json.utf8)
    }

    @Test func defaultsAndValidBoundaries() throws {
        let id = UUID()
        let defaultRule = LocalRepeat(seriesID: id, frequency: .daily)
        #expect(defaultRule.occurrence == LocalRepeat.first)
        #expect(defaultRule.interval == LocalRepeat.intervalRange.lowerBound)
        #expect(defaultRule.anchorDay == nil)
        #expect(defaultRule.skipped == false)
        try defaultRule.validate()

        try LocalRepeat(
            seriesID: id,
            occurrence: 1,
            frequency: .daily,
            interval: LocalRepeat.intervalRange.upperBound
        ).validate()
        try LocalRepeat(
            seriesID: id,
            occurrence: 2,
            frequency: .weekly,
            interval: LocalRepeat.intervalRange.upperBound
        ).validate()
        try LocalRepeat(
            seriesID: id,
            occurrence: 3,
            frequency: .monthly,
            interval: LocalRepeat.intervalRange.lowerBound,
            anchorDay: 1
        ).validate()
        try LocalRepeat(
            seriesID: id,
            occurrence: 4,
            frequency: .monthly,
            interval: LocalRepeat.intervalRange.upperBound,
            anchorDay: 31
        ).validate()
        try LocalRepeat(seriesID: id, frequency: .weekdays, interval: 1).validate()
        try LocalRepeat(
            seriesID: id,
            frequency: .afterCompletion,
            interval: LocalRepeat.intervalRange.upperBound
        ).validate()
    }

    @Test func invalidRangesAndAnchorCombinationsThrow() {
        let id = UUID()
        let invalidRules: [LocalRepeat] = [
            LocalRepeat(seriesID: id, occurrence: 0, frequency: .daily),
            LocalRepeat(seriesID: id, occurrence: -3, frequency: .daily),
            LocalRepeat(seriesID: id, occurrence: .max, frequency: .daily),
            LocalRepeat(seriesID: id, frequency: .daily, interval: 0),
            LocalRepeat(seriesID: id, frequency: .daily, interval: LocalRepeat.intervalRange.upperBound + LocalRepeat.first),
            LocalRepeat(seriesID: id, frequency: .monthly, anchorDay: nil),
            LocalRepeat(seriesID: id, frequency: .monthly, anchorDay: 0),
            LocalRepeat(seriesID: id, frequency: .monthly, anchorDay: LocalRepeat.anchorDayRange.upperBound + LocalRepeat.first),
            LocalRepeat(seriesID: id, frequency: .daily, anchorDay: 1),
            LocalRepeat(seriesID: id, frequency: .weekly, anchorDay: 15),
            LocalRepeat(seriesID: id, frequency: .weekdays, anchorDay: 5),
            LocalRepeat(seriesID: id, frequency: .afterCompletion, anchorDay: 10),
            LocalRepeat(seriesID: id, frequency: .weekdays, interval: 2)
        ]
        for rule in invalidRules {
            #expect(throws: Problem.self) {
                try rule.validate()
            }
        }
    }

    @Test(arguments: LocalRepeat.Frequency.allCases)
    func codableRoundTrip(frequency: LocalRepeat.Frequency) throws {
        let rule = LocalRepeat(
            seriesID: UUID(),
            occurrence: 3,
            frequency: frequency,
            interval: frequency == .weekdays ? 1 : 2,
            anchorDay: frequency == .monthly ? 31 : nil,
            skipped: frequency == .afterCompletion
        )
        let data = try JSONEncoder().encode(rule)
        let decoded = try JSONDecoder().decode(LocalRepeat.self, from: data)
        #expect(decoded == rule)
    }

    @Test func decodingRejectsInvalidEnumAndInvalidValues() {
        let decoder = JSONDecoder()
        let payloads: [Data] = [
            makeJSON(frequency: "yearly"),
            makeJSON(frequency: "DAILY"),
            makeJSON(occurrence: 0, frequency: "daily"),
            makeJSON(occurrence: .max, frequency: "daily"),
            makeJSON(frequency: "daily", interval: 0),
            makeJSON(frequency: "daily", interval: LocalRepeat.intervalRange.upperBound + LocalRepeat.first),
            makeJSON(frequency: "monthly", anchorDay: nil),
            makeJSON(frequency: "monthly", anchorDay: LocalRepeat.anchorDayRange.upperBound + LocalRepeat.first),
            makeJSON(frequency: "daily", anchorDay: 10),
            makeJSON(frequency: "weekdays", interval: 2)
        ]
        for payload in payloads {
            #expect(throws: (any Error).self) {
                try decoder.decode(LocalRepeat.self, from: payload)
            }
        }
    }

    @Test func monthlyClampsAndRestoresAnchorAcrossMonthEndsAndLeapYears() throws {
        let utc = try makeCalendar(identifier: Sample.utc)
        let id = UUID()

        let leapAnchor31 = LocalRepeat(seriesID: id, frequency: .monthly, anchorDay: 31)
        let jan2024 = try makeDate(2024, 1, 31, hour: 18, calendar: utc)
        let feb2024 = try leapAnchor31.nextDay(planned: jan2024, completed: nil, calendar: utc)
        let mar2024 = try leapAnchor31.nextDay(planned: feb2024, completed: nil, calendar: utc)
        let apr2024 = try leapAnchor31.nextDay(planned: mar2024, completed: nil, calendar: utc)
        let may2024 = try leapAnchor31.nextDay(planned: apr2024, completed: nil, calendar: utc)
        let expectedFeb2024 = try makeDate(2024, 2, 29, calendar: utc)
        let expectedMar2024 = try makeDate(2024, 3, 31, calendar: utc)
        let expectedApr2024 = try makeDate(2024, 4, 30, calendar: utc)
        let expectedMay2024 = try makeDate(2024, 5, 31, calendar: utc)
        #expect(feb2024 == expectedFeb2024)
        #expect(mar2024 == expectedMar2024)
        #expect(apr2024 == expectedApr2024)
        #expect(may2024 == expectedMay2024)

        let jan2025 = try makeDate(2025, 1, 31, calendar: utc)
        let feb2025 = try leapAnchor31.nextDay(planned: jan2025, completed: nil, calendar: utc)
        let mar2025 = try leapAnchor31.nextDay(planned: feb2025, completed: nil, calendar: utc)
        let expectedFeb2025 = try makeDate(2025, 2, 28, calendar: utc)
        let expectedMar2025 = try makeDate(2025, 3, 31, calendar: utc)
        #expect(feb2025 == expectedFeb2025)
        #expect(mar2025 == expectedMar2025)

        let jan2000 = try makeDate(2000, 1, 31, calendar: utc)
        let feb2000 = try leapAnchor31.nextDay(planned: jan2000, completed: nil, calendar: utc)
        let expectedFeb2000 = try makeDate(2000, 2, 29, calendar: utc)
        #expect(feb2000 == expectedFeb2000)

        let jan2100 = try makeDate(2100, 1, 31, calendar: utc)
        let feb2100 = try leapAnchor31.nextDay(planned: jan2100, completed: nil, calendar: utc)
        let expectedFeb2100 = try makeDate(2100, 2, 28, calendar: utc)
        #expect(feb2100 == expectedFeb2100)

        let yearlyAnchor29 = LocalRepeat(seriesID: id, frequency: .monthly, interval: 12, anchorDay: 29)
        var cursor = try makeDate(2024, 2, 29, calendar: utc)
        let expectedYearly = [
            try makeDate(2025, 2, 28, calendar: utc),
            try makeDate(2026, 2, 28, calendar: utc),
            try makeDate(2027, 2, 28, calendar: utc),
            try makeDate(2028, 2, 29, calendar: utc)
        ]
        for expected in expectedYearly {
            cursor = try yearlyAnchor29.nextDay(planned: cursor, completed: nil, calendar: utc)
            #expect(cursor == expected)
        }

        let anchor30 = LocalRepeat(seriesID: id, frequency: .monthly, anchorDay: 30)
        let jan15 = try makeDate(2025, 1, 15, calendar: utc)
        let clampedFeb = try anchor30.nextDay(planned: jan15, completed: nil, calendar: utc)
        let restoredMar = try anchor30.nextDay(planned: clampedFeb, completed: nil, calendar: utc)
        let expectedClampedFeb = try makeDate(2025, 2, 28, calendar: utc)
        let expectedRestoredMar = try makeDate(2025, 3, 30, calendar: utc)
        #expect(clampedFeb == expectedClampedFeb)
        #expect(restoredMar == expectedRestoredMar)
    }

    @Test func dailyWeeklyAndWeekdays() throws {
        let utc = try makeCalendar(identifier: Sample.utc)
        let id = UUID()

        let daily = LocalRepeat(seriesID: id, frequency: .daily, interval: 3)
        let base = try makeDate(2026, 3, 1, hour: 14, minute: 30, calendar: utc)
        let expectedDaily = try makeDate(2026, 3, 4, calendar: utc)
        #expect(try daily.nextDay(planned: base, completed: nil, calendar: utc) == expectedDaily)

        let weekly = LocalRepeat(seriesID: id, frequency: .weekly, interval: 2)
        let expectedWeekly = try makeDate(2026, 3, 15, calendar: utc)
        #expect(try weekly.nextDay(planned: base, completed: nil, calendar: utc) == expectedWeekly)

        let weekdays = LocalRepeat(seriesID: id, frequency: .weekdays)
        let friday = try makeDate(2026, 3, 6, calendar: utc)
        let saturday = try makeDate(2026, 3, 7, calendar: utc)
        let sunday = try makeDate(2026, 3, 8, calendar: utc)
        let monday = try makeDate(2026, 3, 9, calendar: utc)
        let tuesday = try makeDate(2026, 3, 10, calendar: utc)
        #expect(try weekdays.nextDay(planned: friday, completed: nil, calendar: utc) == monday)
        #expect(try weekdays.nextDay(planned: saturday, completed: nil, calendar: utc) == monday)
        #expect(try weekdays.nextDay(planned: sunday, completed: nil, calendar: utc) == monday)
        #expect(try weekdays.nextDay(planned: monday, completed: nil, calendar: utc) == tuesday)
    }

    @Test func crossTimezoneUsesSuppliedCalendarDay() throws {
        let utc = try makeCalendar(identifier: Sample.utc)
        let tokyo = try makeCalendar(identifier: Sample.tokyo)
        // 2026-03-08 20:00 UTC is Sunday in UTC, Monday 05:00 in Asia/Tokyo.
        let instant = try makeDate(2026, 3, 8, hour: 20, calendar: utc)
        let rule = LocalRepeat(seriesID: UUID(), frequency: .weekdays)

        let nextUTC = try rule.nextDay(planned: instant, completed: nil, calendar: utc)
        let nextTokyo = try rule.nextDay(planned: instant, completed: nil, calendar: tokyo)
        let expectedUTC = try makeDate(2026, 3, 9, calendar: utc)
        let expectedTokyo = try makeDate(2026, 3, 10, calendar: tokyo)
        #expect(nextUTC == expectedUTC)
        #expect(nextTokyo == expectedTokyo)
    }

    @Test func dstWeekendsAdvanceByLocalCalendarDays() throws {
        let ny = try makeCalendar(identifier: Sample.newYork)
        let weekdays = LocalRepeat(seriesID: UUID(), frequency: .weekdays)
        let dailyTwo = LocalRepeat(seriesID: UUID(), frequency: .daily, interval: 2)

        // Spring forward: Sunday 2026-03-08 (23-hour day).
        let springFriday = try makeDate(2026, 3, 6, hour: 15, calendar: ny)
        let springMonday = try weekdays.nextDay(planned: springFriday, completed: nil, calendar: ny)
        let expectedSpringMonday = try makeDate(2026, 3, 9, calendar: ny)
        #expect(springMonday == expectedSpringMonday)
        #expect(springMonday.timeIntervalSince(ny.startOfDay(for: springFriday)) == 71 * Sample.secondsPerHour)

        let springSaturday = try makeDate(2026, 3, 7, hour: 10, calendar: ny)
        let springAfterTwo = try dailyTwo.nextDay(planned: springSaturday, completed: nil, calendar: ny)
        #expect(springAfterTwo == expectedSpringMonday)
        #expect(springAfterTwo.timeIntervalSince(ny.startOfDay(for: springSaturday)) == 47 * Sample.secondsPerHour)

        // Fall back: Sunday 2026-11-01 (25-hour day).
        let fallFriday = try makeDate(2026, 10, 30, hour: 22, calendar: ny)
        let fallMonday = try weekdays.nextDay(planned: fallFriday, completed: nil, calendar: ny)
        let expectedFallMonday = try makeDate(2026, 11, 2, calendar: ny)
        #expect(fallMonday == expectedFallMonday)
        #expect(fallMonday.timeIntervalSince(ny.startOfDay(for: fallFriday)) == 73 * Sample.secondsPerHour)
    }

    @Test func lateEarlyCompletionAndSkippedBehavior() throws {
        let utc = try makeCalendar(identifier: Sample.utc)
        let id = UUID()
        let planned = try makeDate(2026, 3, 1, calendar: utc)
        let late = try makeDate(2026, 3, 10, calendar: utc)
        let early = try makeDate(2026, 2, 25, calendar: utc)

        let daily = LocalRepeat(seriesID: id, frequency: .daily, interval: 1)
        let expectedDaily = try makeDate(2026, 3, 2, calendar: utc)
        #expect(try daily.nextDay(planned: planned, completed: late, calendar: utc) == expectedDaily)
        #expect(try daily.nextDay(planned: planned, completed: early, calendar: utc) == expectedDaily)

        let weekly = LocalRepeat(seriesID: id, frequency: .weekly, interval: 2)
        let expectedWeekly = try makeDate(2026, 3, 15, calendar: utc)
        #expect(try weekly.nextDay(planned: planned, completed: late, calendar: utc) == expectedWeekly)
        #expect(try weekly.nextDay(planned: planned, completed: early, calendar: utc) == expectedWeekly)

        let monthly = LocalRepeat(seriesID: id, frequency: .monthly, anchorDay: 1)
        let expectedMonthly = try makeDate(2026, 4, 1, calendar: utc)
        #expect(try monthly.nextDay(planned: planned, completed: late, calendar: utc) == expectedMonthly)
        #expect(try monthly.nextDay(planned: planned, completed: early, calendar: utc) == expectedMonthly)

        let afterCompletion = LocalRepeat(seriesID: id, frequency: .afterCompletion, interval: 3)
        let expectedLate = try makeDate(2026, 3, 13, calendar: utc)
        let expectedEarly = try makeDate(2026, 2, 28, calendar: utc)
        #expect(try afterCompletion.nextDay(planned: planned, completed: late, calendar: utc) == expectedLate)
        #expect(try afterCompletion.nextDay(planned: planned, completed: early, calendar: utc) == expectedEarly)
        #expect(throws: Problem.self) {
            try afterCompletion.nextDay(planned: planned, completed: nil, calendar: utc)
        }

        let skippedAfterCompletion = LocalRepeat(seriesID: id, frequency: .afterCompletion, interval: 3, skipped: true)
        let expectedSkipped = try makeDate(2026, 3, 4, calendar: utc)
        #expect(try skippedAfterCompletion.nextDay(planned: planned, completed: nil, calendar: utc) == expectedSkipped)
        #expect(try skippedAfterCompletion.nextDay(planned: planned, completed: late, calendar: utc) == expectedSkipped)
    }

    @Test("本地日历不存在的日期不能悄悄顺延")
    func missingCivilDay() throws {
        let zone = try makeCalendar(identifier: Sample.apia)
        let before = try makeDate(2011, 12, 29, calendar: zone)
        let rule = LocalRepeat(seriesID: UUID(), frequency: .daily)
        #expect(throws: Problem.self) {
            try rule.nextDay(planned: before, completed: nil, calendar: zone)
        }
    }

    @Test func rejectsNonGregorianAndOutOfRangeDates() throws {
        let utc = try makeCalendar(identifier: Sample.utc)
        let id = UUID()
        let valid = try makeDate(2026, 5, 1, calendar: utc)
        let beforeEarliest = try makeDate(1899, 12, 31, calendar: utc)
        let afterLatest = try makeDate(4001, 1, 1, calendar: utc)
        let nonFinite = Date(timeIntervalSinceReferenceDate: .nan)
        let dec30 = try makeDate(4000, 12, 30, calendar: utc)
        let dec31 = PlanPolicy.latest

        for identifier in [Calendar.Identifier.chinese, .iso8601, .japanese] {
            var calendar = Calendar(identifier: identifier)
            calendar.timeZone = try #require(TimeZone(identifier: Sample.utc))
            #expect(throws: Problem.self) {
                try LocalRepeat(seriesID: id, frequency: .daily)
                    .nextDay(planned: valid, completed: nil, calendar: calendar)
            }
        }

        for badDate in [beforeEarliest, afterLatest, nonFinite] {
            #expect(throws: Problem.self) {
                try LocalRepeat(seriesID: id, frequency: .daily)
                    .nextDay(planned: badDate, completed: nil, calendar: utc)
            }
            #expect(throws: Problem.self) {
                try LocalRepeat(seriesID: id, frequency: .daily)
                    .nextDay(planned: valid, completed: badDate, calendar: utc)
            }
            #expect(throws: Problem.self) {
                try LocalRepeat(seriesID: id, frequency: .afterCompletion, skipped: true)
                    .nextDay(planned: valid, completed: badDate, calendar: utc)
            }
        }

        #expect(throws: Problem.self) {
            try LocalRepeat(seriesID: id, frequency: .daily)
                .nextDay(planned: dec31, completed: nil, calendar: utc)
        }
        #expect(throws: Problem.self) {
            try LocalRepeat(seriesID: id, frequency: .weekly)
                .nextDay(planned: dec30, completed: nil, calendar: utc)
        }
        #expect(throws: Problem.self) {
            try LocalRepeat(seriesID: id, frequency: .monthly, anchorDay: 31)
                .nextDay(planned: dec31, completed: nil, calendar: utc)
        }
        #expect(throws: Problem.self) {
            try LocalRepeat(seriesID: id, frequency: .weekdays)
                .nextDay(planned: dec31, completed: nil, calendar: utc)
        }
        #expect(throws: Problem.self) {
            try LocalRepeat(seriesID: id, frequency: .afterCompletion)
                .nextDay(planned: dec30, completed: dec31, calendar: utc)
        }
    }
}
