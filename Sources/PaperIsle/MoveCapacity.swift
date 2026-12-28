import Foundation

/// Read-only simulation of a batch of day changes. The caller chooses the tasks
/// to move. Capacity still includes other projects, even when a filter hides them.
struct MoveCapacity: Equatable, Sendable {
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
    var conflictCount: Int { days.reduce(.zero) { $0 + $1.conflicts } }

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
         busy: CalendarBusyFeed.Result = .init(status: .off), calendar: Calendar = PlanPolicy.calendar) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems, changes.count <= items.count else { throw PlanPolicy.invalid }
        try settings.validate()
        try PlanDependencyValidator.validate(dependencies, items: items)
        _ = try Self.range(for: changes, calendar: calendar)
        let spans = busy.status.showsBusy ? busy.spans : []
        guard spans.allSatisfy({ $0.start.timeIntervalSinceReferenceDate.isFinite &&
            $0.end.timeIntervalSinceReferenceDate.isFinite && $0.start < $0.end }) else { throw PlanPolicy.invalid }

        let limits = try GanttDateBounds.Index(timeBlocks: items, catalog: catalog ?? constraintCatalog)
        var projected = items
        var incoming = [Date: Int](), conflicts = [Date: Int]()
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
            if limits.conflicts(item, on: day, zone: calendar.timeZone) { conflicts[day, default: .zero] += 1 }
            // Replace in place, so a day receiving and sending tasks in the
            // same batch never counts its outgoing rows a second time.
            projected[index].planned = day
        }
        guard changes.keys.allSatisfy({ limits.items[$0] != nil }) else { throw PlanArchivePolicy.stale }

        let targets = incoming.keys.sorted()
        let index = PlanTimeIndex(items: items, catalog: catalog, dependencies: dependencies)
        func summarize(_ source: [PlanItem]) -> [Date: DayCapacitySummary] {
            DayCapacityEngine.summarize(days: targets, items: source, catalog: catalog, timeIndex: index,
                                        settings: settings, busy: spans, calendar: calendar)
        }
        let before = summarize(items)
        try Task.checkCancellation()
        let after = summarize(projected)
        self.status = busy.status
        self.days = try targets.map { day in
            guard let original = before[day], let adjusted = after[day], let count = incoming[day] else {
                throw PlanPolicy.invalid
            }
            // Keep only deducted intervals for confirmation, never event text.
            let meetings = DayCapacityBudget(day: day, settings: settings, busy: spans, calendar: calendar).meetings
            return Day(date: day, before: original, after: adjusted, incoming: count,
                       conflicts: conflicts[day] ?? .zero, meetings: meetings,
                       calendarKnown: busy.status == .ready || busy.status == .off)
        }
    }
}
