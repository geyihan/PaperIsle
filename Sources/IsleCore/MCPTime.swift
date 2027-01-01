import Foundation

/// Wire timestamps are absolute instants, independent of the Mac's time zone.
/// The protocol allows an explicit offset and up to millisecond precision.
package enum MCPTime {
    package static let maxBytes = "YYYY-MM-DDTHH:mm:ss.SSS+HH:mm".utf8.count

    private enum Rule {
        static let invalid = Problem("时间须包含有效日期、时分秒及 Z 或 ±HH:mm 时区，小数秒最多三位。")
        static let syntax = try? NSRegularExpression(
            pattern: #"\A([0-9]{4})-([0-9]{2})-([0-9]{2})T([01][0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9])(?:\.([0-9]{1,3}))?(?:Z|([+-])((?:0[0-9]|1[0-3]):[0-5][0-9]|14:00))\z"#)
        static let format = "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ"
        static let minus = "-", zeroes = "000"
        static let secondsPerHour = 3_600, secondsPerMinute = 60, clockWidth = 2
        static let millis = 1_000, unit = 1, years = 1...9_999
        static let dateFields: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        static let utc: Calendar = {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            return calendar
        }()
        static let instants: Range<Date>? = {
            guard let first = utc.date(from: DateComponents(year: years.lowerBound)),
                  let end = utc.date(from: DateComponents(year: years.upperBound + unit)), first < end else { return nil }
            return first..<end
        }()
        enum Part: Int { case year = 1, month, day, hour, minute, second, fraction, sign, offset }
    }

    package static func parse(_ value: String) throws -> Date {
        guard value.utf8.count <= maxBytes,
              let match = Rule.syntax?.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
        else { throw Rule.invalid }
        func text(_ part: Rule.Part) -> String {
            guard let range = Range(match.range(at: part.rawValue), in: value) else { return String() }
            return String(value[range])
        }
        guard let year = Int(text(.year)), Rule.years.contains(year),
              let month = Int(text(.month)), let day = Int(text(.day)),
              let hour = Int(text(.hour)), let minute = Int(text(.minute)), let second = Int(text(.second)),
              let ms = Int((text(.fraction) + Rule.zeroes).prefix(Rule.zeroes.count)) else { throw Rule.invalid }
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        // Calendar can normalize impossible dates. Require exact civil fields.
        guard let local = Rule.utc.date(from: components),
              Rule.utc.dateComponents(Rule.dateFields, from: local) == components else { throw Rule.invalid }
        let offset = text(.offset)
        var delta = Int.zero
        if !offset.isEmpty {
            guard let hours = Int(offset.prefix(Rule.clockWidth)),
                  let minutes = Int(offset.suffix(Rule.clockWidth)) else { throw Rule.invalid }
            delta = hours * Rule.secondsPerHour + minutes * Rule.secondsPerMinute
            if text(.sign) == Rule.minus { delta = -delta }
        }
        let whole = local.addingTimeInterval(-Double(delta))
        guard Rule.instants?.contains(whole) == true else { throw Rule.invalid }
        return whole.addingTimeInterval(Double(ms) / Double(Rule.millis))
    }

    package static func format(_ date: Date) -> String {
        format(date, truncate: false)
    }

    /// A returned lower bound must never round past its source document.
    package static func lowerBound(_ date: Date) -> String {
        format(date, truncate: true)
    }

    private static func format(_ date: Date, truncate: Bool) -> String {
        let raw = date.timeIntervalSinceReferenceDate
        guard raw.isFinite, Rule.instants?.contains(date) == true else { return String() }
        var whole = Date(timeIntervalSinceReferenceDate: floor(raw))
        var ms = Int((date.timeIntervalSince(whole) * Double(Rule.millis)).rounded())
        if truncate, whole.addingTimeInterval(Double(ms) / Double(Rule.millis)) > date {
            ms -= Rule.unit
        }
        if ms == Rule.millis {
            whole.addTimeInterval(Double(Rule.unit))
            ms = .zero
        }
        let components = Rule.utc.dateComponents(Rule.dateFields, from: whole)
        guard let year = components.year, Rule.years.contains(year), let month = components.month,
              let day = components.day, let hour = components.hour, let minute = components.minute,
              let second = components.second else { return String() }
        return String(format: Rule.format, year, month, day, hour, minute, second, ms)
    }
}
