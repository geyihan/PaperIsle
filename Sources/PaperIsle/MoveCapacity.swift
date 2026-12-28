import Foundation

extension GanttDateBounds {
    /// A local move back to a synced day can reactivate the original exact
    /// start. Validate the second as well as the minute displayed on the grid.
    func validateBatchDay(_ item: PlanItem, on day: Date, inherited: Date?, zone: TimeZone = .current) throws {
        guard item.origin == .omniFocus, item.plannedClock == nil, day == item.remotePlan,
              let inherited else {
            return try validateTimeBlock(for: item, day: day, clock: item.plannedClock, zone: zone)
        }
        try PlanPolicy.validateDate(day)
        try PlanPolicy.validateDate(inherited)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        guard calendar.isDate(inherited, inSameDayAs: day) else {
            return try validateTimeBlock(for: item, day: day, clock: nil, zone: zone)
        }
        guard let clock = PlanClock(date: inherited, in: zone) else { throw PlanPolicy.invalid }
        try validateTimeBlock(for: item, day: day, clock: clock, zone: zone)
        try validate(day: day, clock: clock, due: item.due, zone: zone, exact: inherited)
    }
}

/// Read-only simulation of a batch of day changes. The caller chooses the tasks
/// to move. Capacity still includes other projects, even when a filter hides them.
struct MoveCapacity: Equatable, Sendable {
    /// Show one intersection per source. Do not retain titles, locations or
    /// other tasks' identifiers from outside the visible scope.
    struct Overlap: Equatable, Sendable {
        let task: DateInterval?
        let meeting: DateInterval?
    }

    struct Day: Identifiable, Equatable, Sendable {
        let date: Date
        let before: DayCapacitySummary
        let after: DayCapacitySummary
        let incoming: Int
        let conflicts: Int
        fileprivate let meetings: [DateInterval]
        fileprivate let calendarKnown: Bool

        var id: Date { date }
        var remainingBefore: Int? { remaining(before) }
        var remainingAfter: Int? { remaining(after) }

        // The count limit is independent of Calendar access. In hours mode
        // incomplete busy data can reveal overload, but cannot prove free time.
        private func remaining(_ summary: DayCapacitySummary) -> Int? {
            switch summary.mode {
            case .hours:
                calendarKnown || summary.dailyWorkMinutes == .zero
                    ? max(.zero, summary.availableMinutes - summary.scheduledMinutes) : nil
            case .count:
                max(.zero, summary.dailyCountLimit - summary.scheduledCount)
            }
        }
    }

    let days: [Day]
    let status: CalendarBusyFeed.Status
    let changes: [UUID: Date]
    let restricted: Set<UUID>
    let overlaps: [UUID: Overlap]
    let unverified: Set<UUID>
    private let checkedMeetings: [DateInterval]
    var conflicts: Set<UUID> { restricted.union(overlaps.keys) }
    var conflictCount: Int { conflicts.count }
    var needsAcknowledgement: Bool { !overlaps.isEmpty || !unverified.isEmpty }

    func permitsConfirmation(acknowledged: Bool) -> Bool {
        restricted.isEmpty && (acknowledged || !needsAcknowledgement)
    }

    /// Returning a local override to its original OmniFocus day can restore
    /// the inherited clock. Preview, deadline and overlap checks must agree.
    static func clock(for item: PlanItem, target: Date, catalog: OmniCatalog?,
                      calendar: Calendar = PlanPolicy.calendar) -> PlanClock? {
        var projected = item
        projected.planned = target
        return DayTimelineLayout.resolvedClock(for: projected, on: target, catalog: catalog, calendar: calendar)
    }

    /// Use civil day boundaries, including 23/25-hour days. Validate the range
    /// before accessing EventKit. Both entry points target at most one week.
    static func range(for changes: [UUID: Date], calendar: Calendar = PlanPolicy.calendar) throws -> DateInterval {
        guard !changes.isEmpty, changes.count <= PlanPolicy.maxItems else { throw PlanPolicy.invalid }
        var targets = Set<Date>()
        for target in changes.values {
            try PlanPolicy.validateDate(target)
            guard target == calendar.startOfDay(for: target) else { throw PlanPolicy.invalid }
            targets.insert(target)
            guard targets.count <= PlanPolicy.weekDays else { throw PlanPolicy.invalid }
        }
        guard let start = targets.min(), let last = targets.max(),
              let end = calendar.dateInterval(of: .day, for: last)?.end,
              let limit = calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: start),
              end > start, end <= limit else { throw PlanPolicy.invalid }
        return DateInterval(start: start, end: end)
    }

    init(items: [PlanItem], changes: [UUID: Date], catalog: OmniCatalog? = nil,
         constraintCatalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [],
         settings: PlanCapacitySettings = .init(),
         busy: CalendarBusyFeed.Result = .init(status: .off), calendar: Calendar = PlanPolicy.calendar,
         query: ((DateInterval) -> CalendarBusyFeed.Result)? = nil) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems, changes.count <= items.count else { throw PlanPolicy.invalid }
        try settings.validate()
        try PlanDependencyValidator.validate(dependencies, items: items)
        let base = try Self.range(for: changes, calendar: calendar)

        let limits = try GanttDateBounds.Index(timeBlocks: items, catalog: catalog ?? constraintCatalog)
        var projected = items
        var incoming = [Date: Int](), blocked = Set<UUID>()
        var timed = [UUID: DateInterval]()
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            try PlanPolicy.validateDate(item.planned)
            if let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog),
               !PlanCapacitySettings.estimatedRange.contains(estimate) { throw PlanPolicy.invalid }
            guard let day = changes[item.id] else { continue }
            try item.validate()
            guard item.isUnfinished, item.scheduleParts == nil, let old = item.planned,
                  calendar.startOfDay(for: old) != day else { throw PlanArchivePolicy.stale }
            guard item.moves.count < PlanPolicy.maxMoves else { throw PlanArchivePolicy.historyFull }
            incoming[day, default: .zero] += 1
            // Show the capacity of the entire draft. Omitting a row triggers
            // a new projection with its original day and time restored.
            projected[index].planned = day
            if item.schedulePinned == true || limits.conflicts(item, on: day, zone: calendar.timeZone) {
                // An invalid wall clock must not prevent reviewing the other rows.
                blocked.insert(item.id)
                continue
            }
            guard !GanttScheduleSpan.isMilestone(item, settings: settings) else { continue }
            if let block = try PlannerTimeConflicts.fixedBlock(for: projected[index], catalog: catalog, settings: settings) {
                timed[item.id] = block
            }
        }
        guard changes.keys.allSatisfy({ limits.items[$0] != nil }) else { throw PlanArchivePolicy.stale }

        // A late task can extend into the next day. Check its entire interval
        // without charging that extra day to the target day's capacity.
        let range = DateInterval(start: base.start, end: max(base.end, timed.values.map(\.end).max() ?? base.end))
        try Task.checkCancellation()
        let feed = query?(range) ?? busy
        let spans = feed.status.showsBusy ? feed.spans : []
        guard spans.count <= GanttSlotPlan.maxEvents,
              spans.allSatisfy({ range.start <= $0.start && $0.start < $0.end && $0.end <= range.end })
        else { throw PlanPolicy.invalid }
        let (collisions, meetings) = try Self.check(timed, projected: projected, blocked: blocked, settings: settings,
                                                     catalog: catalog, range: range, spans: spans, calendar: calendar)
        let known = feed.status == .ready || feed.status == .off
        self.changes = changes
        self.restricted = blocked
        self.overlaps = collisions
        self.checkedMeetings = meetings
        self.unverified = known ? [] : Set(timed.keys)
        var conflicts = [Date: Int]()
        for id in blocked.union(collisions.keys) {
            guard let day = changes[id] else { throw PlanArchivePolicy.stale }
            conflicts[day, default: .zero] += 1
        }
        let targets = incoming.keys.sorted()
        let index = PlanTimeIndex(items: items, catalog: catalog, dependencies: dependencies)
        func summarize(_ source: [PlanItem]) -> [Date: DayCapacitySummary] {
            DayCapacityEngine.summarize(days: targets, items: source, catalog: catalog, timeIndex: index,
                                        settings: settings, busy: spans, calendar: calendar)
        }
        let before = summarize(items)
        try Task.checkCancellation()
        let after = summarize(projected)
        self.status = feed.status
        self.days = try targets.map { day in
            guard let original = before[day], let adjusted = after[day], let count = incoming[day] else {
                throw PlanPolicy.invalid
            }
            // Keep only deducted intervals for confirmation, never event text.
            let meetings = DayCapacityBudget(day: day, settings: settings, busy: spans, calendar: calendar).meetings
            return Day(date: day, before: original, after: adjusted, incoming: count,
                       conflicts: conflicts[day] ?? .zero, meetings: meetings,
                       calendarKnown: known)
        }
    }

    private static func check(_ timed: [UUID: DateInterval], projected: [PlanItem], blocked: Set<UUID>,
                              settings: PlanCapacitySettings, catalog: OmniCatalog?, range: DateInterval,
                              spans: [CalendarBusySpan], calendar: Calendar) throws -> ([UUID: Overlap], [DateInterval]) {
        guard !timed.isEmpty else { return ([:], []) }
        // Use the whole archive, matching the capacity roll-up. A scheduled
        // child already reserves the time represented by its parent.
        let scheduled = projected.filter { $0.isUnfinished && $0.planned != nil && !blocked.contains($0.id) }
        let parents = Set(scheduled.compactMap(\.localParentID))
        let remote = Set(scheduled.compactMap { item in item.remoteID.flatMap { catalog?.parents[$0] } })
        let occupied = scheduled.filter { item in
            !parents.contains(item.id) && item.remoteID.map(remote.contains) != true
        }
        let index = try PlannerOccupancy(occupied: occupied, settings: settings, catalog: catalog, range: range)
        // Hourly capacity only deducts meetings inside configured windows.
        // An explicitly timed move can also collide outside those windows.
        var meetings = [DateInterval]()
        if !spans.isEmpty {
            var day = range.start
            while day < range.end {
                try Task.checkCancellation()
                meetings += CalendarBusyEngine.clampedIntervals(on: day, spans: spans, calendar: calendar)
                guard let next = calendar.dateInterval(of: .day, for: day)?.end, next > day else { throw PlanPolicy.invalid }
                day = next
            }
        }
        let ordered = timed.sorted(by: { $0.value.start < $1.value.start })
        // A second or later meeting might change outside the budget windows
        // while the first collision stays the same. Confirm all affected spans.
        var position = ordered.startIndex
        let relevant = meetings.filter { meeting in
            while position < ordered.endIndex && ordered[position].value.end <= meeting.start {
                ordered.formIndex(after: &position)
            }
            return position < ordered.endIndex && ordered[position].value.start < meeting.end
        }
        var cursor = relevant.startIndex
        var result = [UUID: Overlap]()
        for (id, slot) in ordered {
            try Task.checkCancellation()
            guard !index.intervals(for: id).isEmpty else { continue }
            let task = try index.firstOverlap(for: slot, excluding: id)
            while cursor < relevant.endIndex && relevant[cursor].end <= slot.start {
                relevant.formIndex(after: &cursor)
            }
            var calendarHit: DateInterval?
            if cursor < relevant.endIndex, CalendarBusyEngine.overlaps(slot, relevant[cursor]) {
                calendarHit = slot.intersection(with: relevant[cursor])
            }
            if task != nil || calendarHit != nil { result[id] = Overlap(task: task, meeting: calendarHit) }
        }
        return (result, relevant)
    }
}
