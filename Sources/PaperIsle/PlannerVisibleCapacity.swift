import Foundation
import OSLog

/// Roll up reservations on visible days. A task split across days consumes a
/// place on each reserved day. A deadline or an inherited date reserves none.
struct PlannerVisibleCapacity: Sendable {
    enum Issue: Error { case changedZone }
    let days: [DayCapacitySummary]
    let warning: String?
    let scheduledMinutes: Int
    let availableMinutes: Int
    let scheduledCount: Int
    let countLimit: Int
    let unestimatedCount: Int
    let overloadedDays: Int
    let mode: PlanCapacitySettings.Mode

    private enum Policy {
        static let warningField = "日历负载提示"
        static let minuteRange = Int.zero...PlanClock.minutesPerDay
        static let itemRange = Int.zero...PlanPolicy.maxItems
    }

    init(days: [DayCapacitySummary], warning: String? = nil) throws {
        try Task.checkCancellation()
        guard let first = days.first, days.count <= PlanPolicy.maxGrid else { throw PlanPolicy.invalid }
        if let warning { try PlanPolicy.check(warning, Policy.warningField, limit: PlanPolicy.maxFacet) }
        var seen = Set<Date>()
        for day in days {
            try PlanPolicy.validateDate(day.date)
            let closed = day.dailyWorkMinutes == .zero
            guard day.date == PlanPolicy.calendar.startOfDay(for: day.date),
                  seen.insert(day.date).inserted, day.mode == first.mode,
                  Policy.minuteRange.contains(day.dailyWorkMinutes),
                  Policy.minuteRange.contains(day.meetingMinutes),
                  day.availableMinutes == max(.zero, day.dailyWorkMinutes - day.meetingMinutes),
                  (closed ? day.dailyCountLimit == .zero && day.meetingMinutes == .zero :
                     WorkloadPolicy.capacityRange.contains(day.dailyCountLimit)),
                  Policy.itemRange.contains(day.scheduledCount),
                  (.zero...day.scheduledCount).contains(day.unestimatedCount) else { throw PlanPolicy.invalid }
            let known = day.scheduledCount - day.unestimatedCount
            guard day.scheduledMinutes >= known * PlanCapacitySettings.estimatedRange.lowerBound,
                  day.scheduledMinutes <= known * PlanCapacitySettings.estimatedRange.upperBound else {
                throw PlanPolicy.invalid
            }
        }
        self.days = days.sorted { $0.date < $1.date }
        self.warning = warning
        mode = first.mode
        scheduledMinutes = days.reduce(.zero) { $0 + $1.scheduledMinutes }
        availableMinutes = days.reduce(.zero) { $0 + $1.availableMinutes }
        scheduledCount = days.reduce(.zero) { $0 + $1.scheduledCount }
        countLimit = days.reduce(.zero) { $0 + $1.dailyCountLimit }
        unestimatedCount = days.reduce(.zero) { $0 + $1.unestimatedCount }
        overloadedDays = days.filter(\.isOverloaded).count
    }

    static func interval(for period: TaskBoardPeriod) -> DateInterval? {
        guard (try? period.validate()) != nil else { return nil }
        switch period.subset {
        case .period, .doing: return period.interval
        case .done, .overdue, .unscheduled: return nil
        }
    }

    // Stored instants and floating days can straddle a date boundary when
    // travelling. Do not present free time until those parts are reviewed.
    static func needsReview(_ items: [PlanItem], in range: DateInterval,
                            calendar: Calendar = PlanPolicy.calendar) -> Bool {
        func included(_ day: Date) -> Bool { day >= range.start && day < range.end }
        for item in items where item.isUnfinished {
            guard let parts = item.scheduleParts else { continue }
            for part in parts where !part.uses(calendar.timeZone) {
                guard let day = part.displayDay(in: calendar) else { return true }
                if included(day) || included(calendar.startOfDay(for: part.day)) { return true }
            }
        }
        return false
    }

    static func interval(period: TaskBoardPeriod?, horizon: PlanQuadrantHorizon, today: Date) throws -> DateInterval? {
        if let period {
            try period.validate()
            return interval(for: period)
        }
        try PlanPolicy.validateDate(today)
        let calendar = PlanPolicy.calendar
        let day = calendar.startOfDay(for: today)
        return try horizon.window(on: day, calendar: calendar).map {
            DateInterval(start: $0.lowerBound, end: $0.upperBound)
        }
    }

    /// The upper bound is exclusive, including the day after the last legal
    /// cursor. Advance by civil days rather than by a fixed number of seconds.
    private static func dates(in range: DateInterval) throws -> [Date] {
        let calendar = PlanPolicy.calendar
        try PlanPolicy.validateDate(range.start)
        guard range.duration.isFinite, range.start < range.end,
              range.start == calendar.startOfDay(for: range.start) else { throw PlanPolicy.invalid }
        var day = range.start, result = [Date]()
        while day < range.end {
            try Task.checkCancellation()
            try PlanPolicy.validateDate(day)
            guard result.count < PlanPolicy.maxGrid,
                  let next = calendar.dateInterval(of: .day, for: day)?.end,
                  day < next, next <= range.end else { throw PlanPolicy.invalid }
            result.append(day)
            day = next
        }
        return result
    }

    /// The live reader only checks existing access. No authorization prompt
    /// or event content can escape into the summary.
    struct CalendarAccess: Equatable, Sendable {
        let configuration: CalendarBusyFeed.Settings
        let readable: Bool
        let mirrorRevision: UUID

        static var current: Self {
            .init(configuration: CalendarBusyFeed.settings(), readable: CalendarBusyFeed.readable,
                  mirrorRevision: CalendarMirrorIndex.current.revision)
        }

        var unavailable: CalendarBusyFeed.Status? {
            guard configuration.enabled else { return .interrupted }
            guard readable else { return .denied }
            guard !configuration.selection.isEmpty else { return .missing }
            return nil
        }
    }

    static func load(interval: DateInterval?, visible: [PlanItem], allItems: [PlanItem], catalog: OmniCatalog?,
                     dependencies: [PlanDependency], settings: PlanCapacitySettings,
                     calendarEnabled: Bool) throws -> Self? {
        try load(interval: interval, visible: visible, allItems: allItems, catalog: catalog,
                 dependencies: dependencies, settings: settings, calendarEnabled: calendarEnabled,
                 access: { .current }, query: CalendarBusyFeed.query)
    }

    static func load(interval: DateInterval?, visible: [PlanItem], allItems: [PlanItem], catalog: OmniCatalog?,
                     dependencies: [PlanDependency], settings: PlanCapacitySettings, calendarEnabled: Bool,
                     access: () -> CalendarAccess, query: (DateInterval) -> CalendarBusyFeed.Result) throws -> Self? {
        guard let interval else { return nil }
        try Task.checkCancellation()
        let days = try dates(in: interval)
        try settings.validate()
        guard allItems.count <= PlanPolicy.maxItems, visible.count <= allItems.count else {
            throw PlanArchivePolicy.invalidSync
        }
        try PlanDependencyValidator.validate(dependencies, items: allItems)
        try catalog?.validate(items: allItems)
        try LocalTaskTree.check(allItems)
        try WeekIdentities.validate(allItems)
        var positions = [UUID: Int](), seen = Set<UUID>()
        for (index, item) in allItems.enumerated() {
            try Task.checkCancellation()
            guard positions.updateValue(index, forKey: item.id) == nil else { throw PlanArchivePolicy.invalidSync }
            // A child outside the filter can still suppress its parent.
            try PlanPolicy.validateDate(item.planned)
            try item.validateStoredParts()
        }
        for item in visible {
            try Task.checkCancellation()
            guard seen.insert(item.id).inserted, let offset = positions[item.id], allItems[offset] == item,
                  item.origin != .omniFocus || catalog != nil else { throw PlanArchivePolicy.invalidSync }
            try item.validate()
        }
        guard !needsReview(visible, in: interval) else { throw Issue.changedZone }
        let index = PlanTimeIndex(items: allItems, catalog: catalog, dependencies: dependencies)
        func summarize(_ feed: CalendarBusyFeed.Result) throws -> Self {
            try Task.checkCancellation()
            let daily = DayCapacityEngine.summarize(days: days, items: visible, allItems: allItems,
                catalog: catalog, timeIndex: index, settings: settings, busy: feed.spans)
            guard daily.count == days.count else { throw PlanPolicy.invalid }
            return try Self(days: Array(daily.values), warning: feed.status.warning)
        }
        guard calendarEnabled else { return try summarize(.init(status: .off)) }
        let before = access()
        if let status = before.unavailable { return try summarize(.init(status: status)) }
        try Task.checkCancellation()
        let feed = WeekConflictSummary.checked(query(interval), in: interval)
        let result = try summarize(feed)
        let after = access()
        guard before == after, feed.status != .off else {
            PlanArchivePolicy.log.notice("Visible capacity discarded a stale calendar result")
            return try summarize(.init(status: after.unavailable ?? .interrupted))
        }
        return result
    }
}
