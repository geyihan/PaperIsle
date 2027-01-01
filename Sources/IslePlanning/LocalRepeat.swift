import Foundation
import IsleCore

package struct LocalRepeat: Codable, Equatable, Sendable {
    package enum Frequency: String, Codable, CaseIterable, Sendable {
        case daily
        case weekly
        case monthly
        case weekdays
        case afterCompletion
    }

    package static let intervalRange: ClosedRange<Int> = 1...365
    package static let first: Int = 1

    package static let anchorDayRange: ClosedRange<Int> = 1...31
    private static let civilFields: Set<Calendar.Component> = [.year, .month, .day]
    private static let invalid = Problem("请核对本机任务的重复间隔和计划日期。")
    private static let unavailable = Problem("无法计算下一期，请核对计划日期和当前时区。")
    private static let missingCompletion = Problem("完成后重复需要有效的完成日期。")
    private static let workdayRange: Range<Int> = PlanningCalendar.monday..<PlanningCalendar.weekDays

    package let seriesID: UUID
    package let occurrence: Int
    package var frequency: Frequency
    package var interval: Int
    package var anchorDay: Int?
    package var skipped: Bool

    package init(
        seriesID: UUID,
        occurrence: Int = LocalRepeat.first,
        frequency: Frequency,
        interval: Int = LocalRepeat.intervalRange.lowerBound,
        anchorDay: Int? = nil,
        skipped: Bool = false
    ) {
        self.seriesID = seriesID
        self.occurrence = occurrence
        self.frequency = frequency
        self.interval = interval
        self.anchorDay = anchorDay
        self.skipped = skipped
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let seriesID = try container.decode(UUID.self, forKey: .seriesID)
        let occurrence = try container.decode(Int.self, forKey: .occurrence)
        let frequency = try container.decode(Frequency.self, forKey: .frequency)
        let interval = try container.decode(Int.self, forKey: .interval)
        let anchorDay = try container.decodeIfPresent(Int.self, forKey: .anchorDay)
        let skipped = try container.decode(Bool.self, forKey: .skipped)
        self.init(
            seriesID: seriesID,
            occurrence: occurrence,
            frequency: frequency,
            interval: interval,
            anchorDay: anchorDay,
            skipped: skipped
        )
        try validate()
    }

    package func validate() throws {
        guard occurrence >= Self.first, occurrence < Int.max, Self.intervalRange.contains(interval),
              frequency != .weekdays || interval == Self.intervalRange.lowerBound else { throw Self.invalid }
        if frequency == .monthly {
            guard let anchorDay, Self.anchorDayRange.contains(anchorDay) else { throw Self.invalid }
        } else if anchorDay != nil { throw Self.invalid }
    }

    package func nextDay(planned: Date, completed: Date?, calendar: Calendar = PlanningCalendar.calendar) throws -> Date {
        try validate()
        guard calendar.identifier == .gregorian else { throw Self.invalid }
        try PlanningCalendar.validateDate(planned)
        try PlanningCalendar.validateDate(completed)

        let baseDate: Date
        if frequency == .afterCompletion && !skipped {
            guard let completed else { throw Self.missingCompletion }
            baseDate = completed
        } else {
            baseDate = planned
        }

        // Move civil days in GMT and resolve just the result in the supplied
        // zone. A skipped date must not silently become the following day.
        var arithmetic = calendar
        arithmetic.timeZone = .gmt
        let local = calendar.dateComponents(Self.civilFields, from: baseDate)
        guard let baseDay = arithmetic.date(from: local) else { throw Self.unavailable }
        let rawNext = try computeNextDate(from: baseDay, calendar: arithmetic)
        let fields = arithmetic.dateComponents(Self.civilFields, from: rawNext)
        guard let instant = calendar.date(from: fields) else { throw Self.unavailable }
        let next = calendar.startOfDay(for: instant)
        guard next > baseDate, calendar.dateComponents(Self.civilFields, from: next) == fields else {
            throw Self.unavailable
        }
        try PlanningCalendar.validateDate(next)
        return next
    }

    private func computeNextDate(from baseDay: Date, calendar: Calendar) throws -> Date {
        switch frequency {
        case .daily, .afterCompletion, .weekly:
            let days = frequency == .weekly ? interval * PlanningCalendar.weekDays : interval
            guard let next = calendar.date(byAdding: .day, value: days, to: baseDay) else { throw Self.unavailable }
            return next
        case .monthly:
            guard let anchorDay else { throw Self.invalid }
            return try nextMonthlyDate(from: baseDay, anchorDay: anchorDay, calendar: calendar)
        case .weekdays:
            for offset in Self.first...PlanningCalendar.weekDays {
                guard let candidate = calendar.date(byAdding: .day, value: offset, to: baseDay) else {
                    throw Self.unavailable
                }
                if Self.workdayRange.contains(calendar.component(.weekday, from: candidate)) { return candidate }
            }
            throw Self.unavailable
        }
    }

    private func nextMonthlyDate(from baseDay: Date, anchorDay: Int, calendar: Calendar) throws -> Date {
        // Clamp the occurrence only. The rule retains its original day even
        // across several shorter months (including February in leap years).
        guard let currentMonth = calendar.dateInterval(of: .month, for: baseDay),
              let target = calendar.date(byAdding: .month, value: interval, to: currentMonth.start),
              let lastDay = calendar.range(of: .day, in: .month, for: target)?.last else { throw Self.unavailable }
        var parts = calendar.dateComponents([.year, .month], from: target)
        parts.day = min(anchorDay, lastDay)
        guard let result = calendar.date(from: parts) else { throw Self.unavailable }
        return result
    }
}
