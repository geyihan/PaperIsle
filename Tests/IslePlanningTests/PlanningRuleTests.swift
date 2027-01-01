import Foundation
import IsleCore
import IslePlanning
import Testing

@Suite("独立计划模块的存档和日历契约")
struct PlanningRuleTests {
    private enum Sample {
        // Exact sorted JSON written before moving the types across modules.
        static let dependency = Data(#"{"id":"00000000-0000-0000-0000-000000000001","kind":"finishToStart","lagDays":0,"predecessorID":"00000000-0000-0000-0000-000000000002","successorID":"00000000-0000-0000-0000-000000000003"}"#.utf8)
        static let repeatRule = Data(#"{"anchorDay":31,"frequency":"monthly","interval":1,"occurrence":4,"seriesID":"00000000-0000-0000-0000-000000000004","skipped":false}"#.utf8)
        static let january = DateComponents(year: 2024, month: 1, day: 31)
        static let february = DateComponents(year: 2024, month: 2, day: 29)
        static let march = DateComponents(year: 2024, month: 3, day: 31)
        static let friday = DateComponents(year: 2024, month: 3, day: 8)
        static let monday = DateComponents(year: 2024, month: 3, day: 11)
        static let newYork = "America/New_York"
    }

    @Test func existingArchiveBytes() throws {
        let dependency = try JSONDecoder().decode(PlanDependency.self, from: Sample.dependency)
        let rule = try JSONDecoder().decode(LocalRepeat.self, from: Sample.repeatRule)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(dependency) == Sample.dependency)
        #expect(try encoder.encode(rule) == Sample.repeatRule)
    }

    @Test func monthEndSurvivesLeapFebruary() throws {
        let rule = try JSONDecoder().decode(LocalRepeat.self, from: Sample.repeatRule)
        var calendar = PlanningCalendar.calendar
        calendar.timeZone = .gmt
        let january = try #require(calendar.date(from: Sample.january))
        let february = try rule.nextDay(planned: january, completed: nil, calendar: calendar)
        let march = try rule.nextDay(planned: february, completed: nil, calendar: calendar)
        #expect(february == calendar.date(from: Sample.february))
        #expect(march == calendar.date(from: Sample.march))
    }

    @Test func workdayAcrossSpringTransition() throws {
        var calendar = PlanningCalendar.calendar
        calendar.timeZone = try #require(TimeZone(identifier: Sample.newYork))
        let friday = try #require(calendar.date(from: Sample.friday))
        let rule = LocalRepeat(seriesID: UUID(), frequency: .weekdays)
        let next = try rule.nextDay(planned: friday, completed: nil, calendar: calendar)
        #expect(next == calendar.date(from: Sample.monday))
    }

    @Test func localDateBoundsRejectOverflowAndNonFiniteInputs() throws {
        try PlanningCalendar.validateDate(nil)
        try PlanningCalendar.validateDate(PlanningCalendar.earliest)
        try PlanningCalendar.validateDate(PlanningCalendar.latest)
        let rule = LocalRepeat(seriesID: UUID(), frequency: .daily)
        #expect(throws: Problem.self) {
            try rule.nextDay(planned: PlanningCalendar.latest, completed: nil)
        }
        for invalid in [Double.infinity, -.infinity, .nan] {
            #expect(throws: Problem.self) {
                try PlanningCalendar.validateDate(Date(timeIntervalSinceReferenceDate: invalid))
            }
        }
    }
}
