import Foundation
import IsleCore

extension MCPAccess {
    /// Planned values are civil days and optional wall times. A deadline is
    /// an absolute instant. Keep archived civil values independent of the
    /// machine's current time zone so travel cannot invalidate an inbox.
    package struct PlanSchedule: Codable, Equatable, Sendable {
        package let plannedDay: String?
        package let plannedTime: String?
        package let dueAt: String?
        package let estimatedMinutes: Int?

        package static let dayPattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#
        package static let timePattern = #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#
        package static let estimates = Policy.PlanSource.estimatedMinutes

        private enum Rule {
            static let years = Policy.PlanSource.years
            static let monthEnd = 12, dayEnd = 31
            static let dayLength = 10, clockLength = 5
            static let dayParts = 3, clockParts = 2
            static let daySyntax = try? NSRegularExpression(pattern: PlanSchedule.dayPattern)
            static let timeSyntax = try? NSRegularExpression(pattern: PlanSchedule.timePattern)
            static let dateSeparator: Character = "-", clockSeparator: Character = ":"
            static let invalid = Problem("请核对计划日、时刻、截止时间和预计分钟数。")
            static let local = Problem("本机时区内的排期不存在、时刻不唯一，或晚于截止时间。")
            static let dayFields: Set<Calendar.Component> = [.year, .month, .day]
            // The first local day can still be the previous year in UTC.
            // Allow one civil day on each side for archived absolute dates.
            // Proposal admission and creation apply the exact local bounds.
            static let absoluteDates: Range<Date>? = {
                var utc = Calendar(identifier: .gregorian)
                utc.timeZone = .gmt
                let margin = 1
                guard let first = utc.date(from: DateComponents(year: years.lowerBound)),
                      let last = utc.date(from: DateComponents(year: years.upperBound, month: monthEnd, day: dayEnd)),
                      let start = utc.date(byAdding: .day, value: -margin, to: first),
                      let end = utc.date(byAdding: .day, value: margin, to: last), start < end else { return nil }
                return start..<end
            }()
        }

        package init(plannedDay: String? = nil, plannedTime: String? = nil, dueAt: String? = nil,
                     estimatedMinutes: Int? = nil) throws {
            guard plannedDay != nil || dueAt != nil || estimatedMinutes != nil,
                  plannedTime == nil || plannedDay != nil,
                  estimatedMinutes.map(Self.estimates.contains) != false else { throw Rule.invalid }
            self.plannedDay = plannedDay
            self.plannedTime = plannedTime
            self.dueAt = dueAt
            self.estimatedMinutes = estimatedMinutes
            if let plannedDay { _ = try Self.day(plannedDay, in: .gmt) }
            if let plannedTime { _ = try Self.time(plannedTime) }
            if let dueAt, try Rule.absoluteDates?.contains(MCPTime.parse(dueAt)) != true {
                throw Rule.invalid
            }
        }

        private enum CodingKeys: String, CodingKey { case plannedDay, plannedTime, dueAt, estimatedMinutes }

        package init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            func string(_ key: CodingKeys) throws -> String? {
                try fields.contains(key) ? fields.decode(String.self, forKey: key) : nil
            }
            try self.init(plannedDay: string(.plannedDay), plannedTime: string(.plannedTime), dueAt: string(.dueAt),
                          estimatedMinutes: fields.contains(.estimatedMinutes)
                              ? fields.decode(Int.self, forKey: .estimatedMinutes) : nil)
        }

        private static func day(_ raw: String, in zone: TimeZone) throws -> Date {
            guard raw.utf8.count == Rule.dayLength,
                  Rule.daySyntax?.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil
            else { throw Rule.invalid }
            let values = raw.split(separator: Rule.dateSeparator)
            guard values.count == Rule.dayParts, let year = Int(values[0]), Rule.years.contains(year),
                  let month = Int(values[1]), let day = Int(values[2]) else { throw Rule.invalid }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let fields = DateComponents(year: year, month: month, day: day)
            guard let date = calendar.date(from: fields),
                  calendar.dateComponents(Rule.dayFields, from: date) == fields else { throw Rule.invalid }
            return calendar.startOfDay(for: date)
        }

        private static func time(_ raw: String) throws -> (Int, Int) {
            guard raw.utf8.count == Rule.clockLength,
                  Rule.timeSyntax?.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil
            else { throw Rule.invalid }
            let values = raw.split(separator: Rule.clockSeparator)
            guard values.count == Rule.clockParts, let hour = Int(values[0]), let minute = Int(values[1])
            else { throw Rule.invalid }
            return (hour, minute)
        }

        /// Resolve again for a proposal at admission and at local creation.
        /// Previously scheduled read-only tasks may legitimately be overdue.
        package func resolved(in zone: TimeZone = .current) throws
            -> (day: Date?, hour: Int?, minute: Int?, due: Date?) {
            let day = try plannedDay.map { try Self.day($0, in: zone) }
            let time = try plannedTime.map(Self.time)
            let due = try dueAt.map(MCPTime.parse)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            guard let min = calendar.date(from: DateComponents(year: Rule.years.lowerBound)),
                  let max = calendar.date(from: DateComponents(year: Rule.years.upperBound,
                                                              month: Rule.monthEnd, day: Rule.dayEnd)) else {
                throw Rule.invalid
            }
            if let due, !(min...max).contains(due) { throw Rule.invalid }
            var start = day
            if let day, let (hour, minute) = time {
                guard let first = calendar.date(bySettingHour: hour, minute: minute, second: .zero,
                                                of: day, matchingPolicy: .strict, repeatedTimePolicy: .first),
                      calendar.isDate(first, inSameDayAs: day),
                      first == calendar.date(bySettingHour: hour, minute: minute, second: .zero,
                                             of: day, matchingPolicy: .strict, repeatedTimePolicy: .last) else {
                    throw Rule.local
                }
                start = first
            }
            if let start, !(min...max).contains(start) || due.map({ start > $0 }) == true { throw Rule.local }
            return (day, time?.0, time?.1, due)
        }
    }
}
