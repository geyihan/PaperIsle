import Foundation
import IsleCore

/// Keep recurrence and the desktop planner on identical Gregorian bounds.
/// Existing archives use local midnight on the last supported day as their
/// inclusive upper bound, including when a caller supplies a different zone.
package enum PlanningCalendar {
    package static let monday = 2
    package static let weekDays = 7
    package static let calendar: Calendar = {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = .autoupdatingCurrent
        result.firstWeekday = monday
        return result
    }()

    private static let first = DateComponents(year: Policy.PlanSource.years.lowerBound)
    private static let last = DateComponents(year: Policy.PlanSource.years.upperBound, month: 12, day: 31)
    private static let invalid = Problem("计划日期超出可用范围。")
    package static let earliest = calendar.date(from: first) ?? .distantPast
    package static let latest = calendar.date(from: last) ?? .distantFuture

    package static func validateDate(_ date: Date?) throws {
        guard let date else { return }
        guard date.timeIntervalSinceReferenceDate.isFinite, (earliest...latest).contains(date) else {
            throw invalid
        }
    }
}
