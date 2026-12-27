import Foundation
import IsleCore

/// The calendar can move a single timed occurrence. It cannot edit the task,
/// the recorded time or the OmniFocus snapshot that supplied its defaults.
struct CalendarTaskMove {
    static let reason = "Apple 日历改期"
    private static let invalid = Problem(
        "日历时段须在同一天内按整分钟安排，至少 \(DayTimelineLayout.minBlockMinutes) 分钟，且不能跨越夏令时切换。"
    )
    static let unavailable = Problem("仅可调整已排定时刻的未完成任务。父任务、里程碑和历史实例不能从日历改期。")

    let zone: TimeZone
    private let day: Date
    private let clock: PlanClock
    private let minutes: Int
    private let target: DateInterval

    init(_ interval: DateInterval, zone: TimeZone = .current) throws {
        try CalendarSyncPolicy.check(interval)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        guard let minutes = Int(exactly: interval.duration / GanttSlotPlan.secondsPerMinute),
              PlanCapacitySettings.estimatedRange.contains(minutes), minutes >= DayTimelineLayout.minBlockMinutes,
              let bounds = calendar.dateInterval(of: .day, for: interval.start), interval.end <= bounds.end,
              zone.secondsFromGMT(for: interval.start) == zone.secondsFromGMT(for: interval.end),
              let clock = PlanClock(date: interval.start, in: zone),
              clock.exactDate(on: bounds.start, in: zone) == interval.start,
              let end = PlanClock(date: interval.end, in: zone),
              end.exactDate(on: interval.end, in: zone) == interval.end else { throw Self.invalid }
        self.zone = zone
        day = bounds.start
        self.clock = clock
        self.minutes = minutes
        target = interval
    }

    static func validate(_ interval: DateInterval, zone: TimeZone = .current) throws {
        _ = try Self(interval, zone: zone)
    }

    /// Keep the visible wall-clock minute. The sub-minute tail used by the
    /// meeting conflict check is a reservation, not additional task time.
    static func interval(for item: PlanItem, catalog: OmniCatalog?, settings: PlanCapacitySettings,
                         calendar: Calendar = PlanPolicy.calendar) throws -> DateInterval? {
        guard let day = item.planned,
              let clock = DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog, calendar: calendar)
        else { return nil }
        let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) ?? settings.defaultBlockMinutes
        let block = try MeetingSchedule.interval(day: day, clock: clock, minutes: minutes, calendar: calendar)
        try validate(block, zone: calendar.timeZone)
        return block
    }

    func applying(to item: PlanItem, items: [PlanItem], catalog: OmniCatalog?,
                  preferences: PlanPreferences) throws -> PlanItem {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        let settings = preferences.effectiveCapacity
        try CalendarTaskProjection.Eligibility(items: items, catalog: catalog, settings: settings).check(item)
        guard let current = try Self.interval(for: item, catalog: catalog, settings: settings, calendar: calendar)
        else { throw Self.unavailable }
        guard try preferences.workScope.resolve(catalog: catalog).includes(item) else { throw PlanWorkScope.outside }
        guard target != current else { return item }
        var indexed = [UUID: PlanItem]()
        for row in items {
            guard indexed.updateValue(row, forKey: row.id) == nil else { throw PlanPolicy.invalid }
        }
        let bounds = try GanttDateBounds.Index(items: indexed, catalog: catalog).resolve(item)
        try bounds.validate(day: day, clock: clock, due: item.due, zone: zone, exact: target.start)

        var result = item
        if target.start != current.start {
            // schedule() keeps the archived midnight for a same-day move after
            // travel. Resolve any inherited clock against that exact value.
            if item.planned.map(calendar.startOfDay) != day { result.planned = day }
            result.plannedClock = nil
            if DayTimelineLayout.resolvedClock(for: result, on: day, catalog: catalog, calendar: calendar) != clock {
                result.plannedClock = clock
            }
        }
        // A time-only move must preserve short estimates and omitted defaults.
        // Returning to the source duration releases the local override.
        if target.duration != current.duration {
            result.estimatedMinutes = nil
            let remote = PlanTimeModel.effectiveEstimatedMinutes(for: result, catalog: catalog)
                ?? settings.defaultBlockMinutes
            if item.origin != .omniFocus || max(remote, DayTimelineLayout.minBlockMinutes) != minutes {
                result.estimatedMinutes = minutes
            }
        }
        return result
    }
}
