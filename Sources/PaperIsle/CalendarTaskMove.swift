import Foundation
import IsleCore

/// The calendar can move a single timed occurrence. It cannot edit the task,
/// the recorded time or the OmniFocus snapshot that supplied its defaults.
struct CalendarTaskMove {
    static let reason = "Apple 日历改期"
    private static func invalid(minimum: Int) -> Problem {
        Problem("日历时段须在同一天内按整分钟安排，至少 \(minimum) 分钟，且不能跨越夏令时切换。")
    }
    static let unavailable = Problem("仅可调整已排定时刻的未完成任务。父任务、里程碑和历史实例不能从日历改期。")
    static let pinned = Problem("排期已固定，无法接收 Apple 日历改期。")

    static func isPinned(_ item: PlanItem) -> Bool {
        item.schedulePinned == true || item.scheduleParts?.first?.schedulePinned == true
    }

    let zone: TimeZone
    private let day: Date
    private let clock: PlanClock
    private let minutes: Int
    private let target: DateInterval

    init(_ interval: DateInterval, zone: TimeZone = .current, for item: PlanItem? = nil) throws {
        try CalendarSyncPolicy.check(interval)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        let minimum = item?.scheduleParts == nil ? DayTimelineLayout.minBlockMinutes : PlanSchedulePart.minutesRange.lowerBound
        guard let minutes = Int(exactly: interval.duration / GanttSlotPlan.secondsPerMinute),
              PlanCapacitySettings.estimatedRange.contains(minutes), minutes >= minimum,
              let bounds = calendar.dateInterval(of: .day, for: interval.start), interval.end <= bounds.end,
              zone.secondsFromGMT(for: interval.start) == zone.secondsFromGMT(for: interval.end),
              let clock = PlanClock(date: interval.start, in: zone),
              clock.exactDate(on: bounds.start, in: zone) == interval.start,
              let end = PlanClock(date: interval.end, in: zone),
              end.exactDate(on: interval.end, in: zone) == interval.end else { throw Self.invalid(minimum: minimum) }
        self.zone = zone
        day = bounds.start
        self.clock = clock
        self.minutes = minutes
        target = interval
    }

    static func validate(_ interval: DateInterval, zone: TimeZone = .current, for item: PlanItem? = nil) throws {
        _ = try Self(interval, zone: zone, for: item)
    }

    /// Calendar supplies an actual end, unlike a date-only drop. Match the search
    /// window for local civil dates and retain the exact OmniFocus deadline.
    private func validateSingleSlot(for item: PlanItem, bounds: GanttDateBounds, reservation: DateInterval) throws {
        try bounds.validateTimeBlock(for: item, day: day, clock: clock, zone: zone)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        guard let civilDay = calendar.dateInterval(of: .day, for: day), reservation.end <= civilDay.end else {
            throw Self.invalid(minimum: DayTimelineLayout.minBlockMinutes)
        }
        for due in [item.due, bounds.inheritedDue].compactMap({ $0 }) {
            try PlanPolicy.validateDate(due)
            let end: Date
            if item.origin != .omniFocus && due == calendar.startOfDay(for: due) {
                guard let civil = calendar.dateInterval(of: .day, for: due) else { throw PlanPolicy.invalid }
                end = civil.end
            } else { end = due }
            guard reservation.end <= end else { throw PlanDeadline.exceeded }
        }
    }

    /// Keep the visible wall-clock minute. The sub-minute tail used by the
    /// meeting conflict check is a reservation, not additional task time.
    static func interval(for item: PlanItem, catalog: OmniCatalog?, settings: PlanCapacitySettings,
                         calendar: Calendar = PlanPolicy.calendar) throws -> DateInterval? {
        // One occurrence owns one EventKit receipt. Never stretch its first
        // reservation to the whole estimate or round a short part up to grid height.
        if let parts = item.scheduleParts {
            guard let first = parts.first else { throw PlanPolicy.invalid }
            let block = try first.interval(calendar: calendar)
            try validate(block, zone: calendar.timeZone, for: item)
            return block
        }
        guard let day = item.planned,
              let clock = DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog, calendar: calendar)
        else { return nil }
        let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) ?? settings.defaultBlockMinutes
        let block = try MeetingSchedule.interval(day: day, clock: clock, minutes: minutes, calendar: calendar)
        try validate(block, zone: calendar.timeZone)
        return block
    }

    /// Used both for the preview and at commit. Deliberately preserve order:
    /// moving past another part must not silently switch the linked reservation.
    func movingFirstPart(of item: PlanItem, bounds: GanttDateBounds) throws -> PlanItem {
        guard zone == .current, var parts = item.scheduleParts, var first = parts.first else {
            throw CalendarSyncPolicy.changed
        }
        if !PlanPolicy.calendar.isDate(first.day, inSameDayAs: day) { first.day = day }
        first.clock = clock
        first.minutes = minutes
        parts[parts.startIndex] = first
        var result = item
        result.scheduleParts = parts
        result.planned = first.day
        result.plannedClock = clock
        try result.validateStoredParts()
        try bounds.validateParts(for: result)
        return result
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
        guard !Self.isPinned(item) else { throw Self.pinned }
        var indexed = [UUID: PlanItem]()
        for row in items {
            guard indexed.updateValue(row, forKey: row.id) == nil else { throw PlanPolicy.invalid }
        }
        let bounds = try GanttDateBounds.Index(items: indexed, catalog: catalog).resolve(item)
        if item.scheduleParts != nil { return try movingFirstPart(of: item, bounds: bounds) }
        return try projectSingleSlot(for: item, current: current, bounds: bounds, catalog: catalog, settings: settings).item
    }

    /// Returning to a synced clock can restore a sub-minute OmniFocus tail.
    /// Check the same reservation at preview and commit, keeping the rounded
    /// EventKit interval for matching receipts and preserving the task estimate.
    func projectSingleSlot(for item: PlanItem, current: DateInterval, bounds: GanttDateBounds,
                           catalog: OmniCatalog?, settings: PlanCapacitySettings) throws
        -> (item: PlanItem, reservation: DateInterval) {
        guard item.scheduleParts == nil, minutes >= DayTimelineLayout.minBlockMinutes else {
            throw Self.invalid(minimum: DayTimelineLayout.minBlockMinutes)
        }
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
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
        guard let reservation = try MeetingSchedule.interval(for: result, catalog: catalog, settings: settings,
                                                              calendar: calendar),
              reservation.start == target.start, reservation.end >= target.end else { throw CalendarSyncPolicy.changed }
        try validateSingleSlot(for: item, bounds: bounds, reservation: reservation)
        return (result, reservation)
    }
}
