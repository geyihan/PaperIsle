import Foundation
import IsleCore

/// A [start, end) wall-clock interval on one civil day. Actual dates and
/// daylight-saving transitions are resolved by the consumer for that day.
struct PlanAvailabilityWindow: Codable, Hashable, Sendable {
    static let maxPerDay = 8
    static let weekdays = 1...PlanPolicy.weekDays
    static let mondayFirst = Array(PlanPolicy.monday...PlanPolicy.weekDays) + [weekdays.lowerBound]

    private enum Issue {
        static let limit = Problem("每天最多可设置 \(maxPerDay) 个时段。")
        static let bounds = Problem("开始和结束须在同一天，且结束晚于开始。")
        static let overlap = Problem("同一天的可用时段不能重叠。")
    }

    var start: PlanClock
    var end: PlanClock

    static func ordered(_ windows: [Self]) throws -> [Self] {
        guard windows.count <= maxPerDay else { throw Issue.limit }
        // Check components before computing totalMinutes or comparing clocks.
        // Decoded Int values can overflow the hour-to-minute conversion.
        for window in windows {
            guard (try? window.start.validate()) != nil, (try? window.end.validate()) != nil,
                  window.start < window.end else { throw Issue.bounds }
        }
        let sorted = windows.sorted { $0.start < $1.start }
        for (previous, next) in zip(sorted, sorted.dropFirst()) where previous.end > next.start {
            throw Issue.overlap
        }
        return sorted
    }

    /// Seed a new row in an actual gap. Prefer a full block after existing
    /// windows, then a shorter editable interval when the day is nearly full.
    static func suggestion(among windows: [Self], minutes: Int) -> Self? {
        guard PlanCapacitySettings.blockChoices.contains(minutes), windows.count < maxPerDay,
              let sorted = try? ordered(windows) else { return nil }
        let midnight = PlanClock(hour: .zero, minute: .zero)
        let last = PlanClock(hour: PlanClock.maxHour, minute: PlanClock.maxMinute)
        let gaps = zip([midnight] + sorted.map(\.end), sorted.map(\.start) + [last])
            .filter { $0.0 < $0.1 }
        guard let (start, end) = gaps.last(where: { $0.1.totalMinutes - $0.0.totalMinutes >= minutes })
                ?? gaps.last else { return nil }
        let duration = min(minutes, end.totalMinutes - start.totalMinutes)
        let first = start == midnight && end != last ? end.totalMinutes - duration : start.totalMinutes
        func clock(_ value: Int) -> PlanClock {
            PlanClock(hour: value / PlanClock.minutesPerHour, minute: value % PlanClock.minutesPerHour)
        }
        return Self(start: clock(first), end: clock(first + duration))
    }
}

extension PlanCapacitySettings {
    var defaultAvailabilityWindow: PlanAvailabilityWindow {
        get { PlanAvailabilityWindow(start: workdayStart, end: workdayEnd) }
        set {
            guard newValue != defaultAvailabilityWindow else { return }
            workdayStart = newValue.start
            workdayEnd = newValue.end
            if availabilityWindows == nil { availabilityWindows = [:] }
        }
    }

    func validateAvailability() throws {
        guard let availabilityWindows else { return }
        guard availabilityWindows.count <= PlanPolicy.weekDays,
              availabilityWindows.keys.allSatisfy(PlanAvailabilityWindow.weekdays.contains) else {
            throw Self.invalid
        }
        for windows in availabilityWindows.values {
            _ = try PlanAvailabilityWindow.ordered(windows)
        }
    }

    /// Calendar weekday numbers are independent of firstWeekday. A malformed
    /// override must never silently re-enable the default interval.
    func windows(on day: Date, calendar: Calendar = PlanPolicy.calendar) -> [PlanAvailabilityWindow] {
        guard (try? PlanPolicy.validateDate(day)) != nil else { return [] }
        let key = calendar.component(.weekday, from: day)
        guard PlanAvailabilityWindow.weekdays.contains(key) else { return [] }
        let windows = availabilityWindows?[key] ?? [defaultAvailabilityWindow]
        return (try? PlanAvailabilityWindow.ordered(windows)) ?? []
    }
}
