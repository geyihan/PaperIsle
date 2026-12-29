import Foundation
import IsleCore

/// Read-only, title-free availability for one authorized Gantt snapshot.
/// Intervals are half-open. Floating work consumes minutes but has no invented start.
struct GanttSlotPlan: Sendable {
    static let horizon = PlanPolicy.weekDays * 2
    static let resultLimit = 3
    static let maxEvents = PlanPolicy.maxItems
    static let secondsPerMinute: TimeInterval = 60

    enum MeetingBudget: Sendable { case workingHours, civilDay }

    struct Day: Sendable {
        let gaps: [DateInterval]
        let availableMinutes: Int
    }
    let days: [Day]
    /// A capacity preview returns only summaries. Today's picker also needs
    /// them alongside gaps to credit an existing reservation for the same task.
    let capacitySummaries: [DayCapacitySummary]
    /// For today's picker only. A key also means this execution already
    /// occupies one place. Keeping its segments frees no minutes.
    let firstDayCredits: [UUID: Int]
    private let calendar: Calendar
    private let settings: PlanCapacitySettings
    let usedCalendar: Bool
    let hasFloatingWork: Bool
    let hasDefaultBlocks: Bool

    init(range: DateInterval, now: Date, settings: PlanCapacitySettings,
         feed: CalendarBusyFeed.Result, enabled: Bool, readable: Bool,
         scheduled: [PlanItem], catalog: OmniCatalog?, calendar: Calendar = PlanPolicy.calendar,
         includeWeekends: Bool = false, meetingBudget: MeetingBudget = .workingHours,
         capacityOnly: Bool = false, extendingTaskID: UUID? = nil, includeFullDays: Bool = false) throws {
        try settings.validate()
        try PlanPolicy.validateDate(now)
        try PlanPolicy.validateDate(range.start)
        try PlanPolicy.validateDate(range.end)
        guard range.duration > 0, scheduled.count <= PlanPolicy.maxItems,
              !capacityOnly || (meetingBudget == .civilDay && extendingTaskID == nil),
              !enabled || (readable && feed.status == .ready && feed.spans.count <= Self.maxEvents)
        else { throw PlanPolicy.invalid }
        self.calendar = calendar
        self.settings = settings
        usedCalendar = enabled
        let events: [CalendarBusySpan] = try (enabled ? feed.spans : []).compactMap { span in
            guard span.start.timeIntervalSinceReferenceDate.isFinite,
                  span.end.timeIntervalSinceReferenceDate.isFinite, span.start < span.end
            else { throw PlanPolicy.invalid }
            guard !span.displayOnly, !span.isAllDay, span.end > range.start, span.start < range.end else { return nil }
            return .init(start: max(span.start, range.start), end: min(span.end, range.end), isAllDay: false)
        }
        let first = calendar.startOfDay(for: max(now, range.start))
        guard let stop = calendar.date(byAdding: .day, value: Self.horizon, to: first) else { throw PlanPolicy.invalid }
        let last = min(stop, range.end)
        var counts = [Date: Int](), loads = [Date: Int](), fixed = [CalendarBusySpan]()
        var unverifiedDays = Set<Date>()
        var replacements = [UUID: (distributed: Int, booked: Int)]()
        var startDayEstimates = [Date: Int](), defaults = [Date: Int]()
        var floating = false, guessed = false
        for task in scheduled where !task.missing && (task.status == .todo || task.status == .doing) {
            try Task.checkCancellation()
            // The first part is mirrored to planned/plannedClock for navigation.
            // Neither that mirror nor the remaining estimate occupies another slot.
            if let parts = task.scheduleParts {
                try task.validateStoredParts()
                var counted = Set<Date>()
                for part in parts {
                    guard let day = part.displayDay(in: calendar) else { throw PlanPolicy.invalid }
                    guard day >= first, day < last else { continue }
                    // Adding a segment to an already occupied day does not need
                    // a second task place. Always retain its minutes and clock.
                    if task.id != extendingTaskID, counted.insert(day).inserted {
                        counts[day, default: .zero] += 1
                    }
                    if includeFullDays, day == first { replacements[task.id] = (.zero, .zero) }
                    loads[day, default: .zero] += part.minutes
                    if meetingBudget == .civilDay {
                        startDayEstimates[day, default: .zero] += part.minutes
                    }
                    // An archived civil date survives travel. Its clock cannot
                    // safely establish free time in a different time zone.
                    guard part.uses(calendar.timeZone) else {
                        unverifiedDays.insert(day)
                        continue
                    }
                    let interval = try part.interval(calendar: calendar)
                    if !capacityOnly { fixed.append(.init(start: interval.start, end: interval.end, isAllDay: false)) }
                }
                continue
            }
            guard let planned = task.planned, planned < last else { continue }
            try PlanPolicy.validateDate(planned)
            let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: task, catalog: catalog)
            let minutes = estimate ?? settings.defaultBlockMinutes
            guard PlanCapacitySettings.estimatedRange.contains(minutes),
                  PlanCapacitySettings.durationDaysRange.contains(task.durationDays ?? 1),
                  let span = GanttScheduleSpan.resolve(for: task, planned: planned, catalog: catalog,
                                                       settings: settings, calendar: calendar)
            else { throw PlanPolicy.invalid }
            guard !span.isMilestone else { continue }
            if meetingBudget == .civilDay, let estimate, span.startDay >= first {
                startDayEstimates[span.startDay, default: .zero] += estimate
            }
            // Match the day timeline. Daily load is spread over civil days, but
            // the visible time block on the start day must remain fully occupied.
            let load = (minutes + span.durationDays - 1) / span.durationDays
            let resolved = DayTimelineLayout.resolvedClock(for: task, on: span.startDay, catalog: catalog,
                                                           calendar: calendar)
            if includeFullDays, resolved == nil, span.startDay == first {
                replacements[task.id] = (load, meetingBudget == .civilDay ? estimate ?? .zero : .zero)
            }
            if let clock = resolved {
                let held = max(DayTimelineLayout.minBlockMinutes, minutes)
                guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: span.startDay) else {
                    throw PlanPolicy.invalid
                }
                if span.estimatedEnd < first && tomorrow.addingTimeInterval(Double(held) * Self.secondsPerMinute) <= first {
                    continue
                }
                guard let start = clock.exactDate(on: span.startDay, in: calendar.timeZone) else { throw PlanPolicy.invalid }
                let offset = try DayTimelineLayout.syncedOffset(for: task, start: start, catalog: catalog)
                let blockEnd = start.addingTimeInterval(Double(held) * Self.secondsPerMinute + offset)
                let end = span.durationDays > 1 ? min(blockEnd, tomorrow) : blockEnd
                if end > first && start < last {
                    if !capacityOnly { fixed.append(.init(start: start, end: end, isAllDay: false)) }
                    guessed = guessed || estimate == nil
                }
            }
            var day = max(span.startDay, first)
            while day <= span.estimatedEnd && day < last {
                counts[day, default: 0] += 1
                let startsHere = resolved != nil && day == span.startDay
                loads[day, default: 0] += startsHere ? max(load, DayTimelineLayout.minBlockMinutes) : load
                if (capacityOnly || includeFullDays) && estimate == nil { defaults[day, default: .zero] += 1 }
                floating = floating || !startsHere
                guessed = guessed || estimate == nil
                guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { throw PlanPolicy.invalid }
                day = next
            }
        }
        // Recompute both budgets without the proposed date-only reservation.
        // Subtracting the entire estimate from their maximum could also
        // release minutes belonging to yesterday's multi-day work.
        let distributed = loads[first, default: .zero]
        let booked = startDayEstimates[first, default: .zero]
        firstDayCredits = replacements.mapValues {
            max(distributed, booked) - max(distributed - $0.distributed, booked - $0.booked)
        }
        hasFloatingWork = floating
        hasDefaultBlocks = guessed
        let occupied = capacityOnly ? [] : events + fixed
        var output = [Day](), summaries = [DayCapacitySummary]()
        var day = first
        while day < last {
            try Task.checkCancellation()
            guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { throw PlanPolicy.invalid }
            defer { day = next }
            guard capacityOnly || includeWeekends || !calendar.isDateInWeekend(day) else { continue }
            let budget = DayCapacityBudget(day: day, settings: settings, busy: events, calendar: calendar)
            // Honor the higher of the start day's booked estimates and the
            // distributed loads without charging the same work twice.
            let reserved = max(loads[day, default: .zero], startDayEstimates[day, default: .zero])
            if capacityOnly || includeFullDays {
                summaries.append(DayCapacitySummary(date: day, mode: settings.mode,
                    dailyWorkMinutes: budget.dailyWorkMinutes, meetingMinutes: budget.meetingMinutes,
                    availableMinutes: budget.availableMinutes, scheduledMinutes: reserved,
                    unestimatedCount: defaults[day, default: .zero], scheduledCount: counts[day, default: .zero],
                    dailyCountLimit: budget.dailyCountLimit))
                if capacityOnly { continue }
            }
            guard !unverifiedDays.contains(day), let defaultWindow = budget.windows.first else { continue }
            let capacity: Int
            switch settings.mode {
            case .count:
                capacity = counts[day, default: .zero] < budget.dailyCountLimit ? budget.dailyWorkMinutes : .zero
            case .hours:
                let free: Int
                if meetingBudget == .workingHours && settings.availabilityWindows == nil {
                    // Legacy Gantt only budgets meetings inside the one working window.
                    let meetings = CalendarBusyEngine.clampedIntervals(on: day, spans: events, calendar: calendar)
                        .reduce(TimeInterval.zero) { sum, event in
                            sum + max(.zero, min(defaultWindow.end, event.end)
                                .timeIntervalSince(max(defaultWindow.start, event.start)))
                        }
                    free = settings.dailyWorkMinutes - Int(ceil(meetings / Self.secondsPerMinute))
                } else {
                    free = budget.availableMinutes
                }
                capacity = free - reserved
            }
            guard capacity > .zero || includeFullDays else { continue }
            let blocked = CalendarBusyEngine.clampedIntervals(on: day, spans: occupied, calendar: calendar)
            var gaps = [DateInterval]()
            for window in budget.windows {
                var cursor = max(window.start, now, range.start)
                let until = min(window.end, last)
                guard cursor < until else { continue }
                for busy in blocked {
                    if busy.start >= until { break }
                    if busy.start > cursor { gaps.append(.init(start: cursor, end: busy.start)) }
                    cursor = max(cursor, busy.end)
                    if cursor >= until { break }
                }
                if cursor < until { gaps.append(.init(start: cursor, end: until)) }
            }
            if !gaps.isEmpty { output.append(Day(gaps: gaps, availableMinutes: max(.zero, capacity))) }
        }
        days = output
        capacitySummaries = summaries
    }

    func slots(for task: PlanItem, earliest: Date? = nil) throws -> [DateInterval] {
        guard task.origin == .local, !task.missing, task.status == .todo || task.status == .doing,
              task.scheduleParts == nil, task.planned == nil, task.plannedClock == nil, (task.durationDays ?? 1) == 1,
              !GanttScheduleSpan.isMilestone(task, settings: settings),
              let minutes = task.estimatedMinutes, PlanCapacitySettings.estimatedRange.contains(minutes)
        else { return [] }
        if let earliest { try PlanPolicy.validateDate(earliest) }
        var deadline = task.due
        if let due = task.due {
            try PlanPolicy.validateDate(due)
            if calendar.startOfDay(for: due) == due {
                guard let interval = calendar.dateInterval(of: .day, for: due) else { throw PlanPolicy.invalid }
                deadline = interval.end
            }
        }
        let reserved = max(minutes, DayTimelineLayout.minBlockMinutes)
        var result = [DateInterval]()
        for day in days where day.availableMinutes >= reserved {
            try Task.checkCancellation()
            for gap in day.gaps {
                let raw = max(gap.start, earliest ?? gap.start).timeIntervalSinceReferenceDate
                let start = Date(timeIntervalSinceReferenceDate: ceil(raw / Self.secondsPerMinute) * Self.secondsPerMinute)
                let end = start.addingTimeInterval(Double(reserved) * Self.secondsPerMinute)
                guard end <= gap.end, end <= (deadline ?? gap.end),
                      PlanClock(date: start, in: calendar.timeZone)?.exactDate(on: start, in: calendar.timeZone) == start
                else { continue }
                result.append(.init(start: start, end: end))
                break
            }
            if result.count == Self.resultLimit { break }
        }
        return result
    }
}

struct GanttSlotChoices: Sendable {
    struct Candidate: Identifiable, Equatable, Sendable {
        let task: PlanItem
        let deadline: Date?
        let earliest: Date?
        var id: UUID { task.id }
    }

    struct Scope: Equatable, Sendable {
        let input: GanttDependencyChoices.Input
        let projects: Set<String>
        let range: DateInterval
        let zone: TimeZone
        let usesCalendar: Bool
    }
    let scope: Scope
    let id = UUID()
    let plan: GanttSlotPlan
    let candidates: [Candidate]
    let lags: GanttLagArchive.Snapshot

    init(input: GanttDependencyChoices.Input, projects: Set<String>, range: DateInterval, now: Date,
         feed: CalendarBusyFeed.Result, enabled: Bool, readable: Bool, items: [PlanItem],
         catalog: OmniCatalog?, preferences: PlanPreferences, dependencies: [PlanDependency],
         archive: GanttLagArchive) throws {
        scope = Scope(input: input, projects: projects, range: range, zone: .current, usesCalendar: enabled)
        let directory = input.enabled ? catalog : nil
        let board = try TaskBoardScope(items: items, catalog: directory, version: input.version,
            enabled: input.enabled, preferences: preferences, dependencies: dependencies, filter: input.filter, now: now)
        let settings = preferences.effectiveCapacity
        let visibility = try GanttVisibility.decode(input.visibility)
        let snapshot = try archive.read(version: input.version, items: items, dependencies: dependencies)
        lags = snapshot
        plan = try GanttSlotPlan(range: range, now: now, settings: settings, feed: feed, enabled: enabled,
            readable: readable, scheduled: board.cards.values.map(\.item), catalog: directory)
        var visible = [UUID: PlanItem]()
        var parents = [UUID: UUID](), localDue = [UUID: Date]()
        for item in items {
            try Task.checkCancellation()
            parents[item.id] = item.localParentID
            if item.origin == .local { localDue[item.id] = item.due }
            let key = GanttProjection.projectKey(for: item)
            guard board.visible.contains(item.reviewIdentity), !visibility.hidden.contains(key),
                  projects.isEmpty || projects.contains(key) else { continue }
            visible[item.id] = item
        }
        var floor = [UUID: Date](), ceiling = [UUID: Date](), blocked = Set<UUID>()
        for edge in dependencies {
            try Task.checkCancellation()
            // Do not create an ordering conflict or silently move an existing successor.
            if let target = visible[edge.successorID], target.status != .done {
                if let planned = target.planned {
                    let lag = snapshot.days[edge.id] ?? .zero
                    let calendar = PlanPolicy.calendar
                    guard let last = calendar.date(byAdding: .day, value: -(GanttLagPolicy.followingDay + lag),
                                                   to: calendar.startOfDay(for: planned)) else { throw PlanPolicy.invalid }
                    try PlanPolicy.validateDate(last)
                    ceiling[edge.predecessorID] = min(ceiling[edge.predecessorID] ?? last, last)
                }
            } else {
                blocked.insert(edge.predecessorID)
            }
            guard let task = visible[edge.predecessorID], task.status == .done, let end = task.completed,
                  let next = GanttLagPolicy.earliest(after: end, days: snapshot.days[edge.id] ?? 0,
                                                     calendar: PlanPolicy.calendar) else {
                blocked.insert(edge.successorID)
                continue
            }
            floor[edge.successorID] = max(floor[edge.successorID] ?? next, next)
        }
        var rows = [Candidate]()
        for id in board.order {
            try Task.checkCancellation()
            guard let card = board.cards[id], card.action == .ready, let item = visible[card.item.id],
                  item.origin == .local, item.scheduleParts == nil, item.planned == nil, item.plannedClock == nil,
                  !GanttScheduleSpan.isMilestone(item, settings: settings),
                  let estimate = item.estimatedMinutes, PlanCapacitySettings.estimatedRange.contains(estimate),
                  estimate <= settings.dailyWorkMinutes, (item.durationDays ?? 1) == 1 else { continue }
            var current: UUID? = item.id, earliest: Date?
            var limits = GanttDateBounds(inheritedDue: card.deadline)
            var depth = 0
            while let ancestor = current, !blocked.contains(ancestor), depth <= PlanPolicy.maxDepth {
                if let next = floor[ancestor] { earliest = max(earliest ?? next, next) }
                limits.inheritedDue = limits.deadline(localDue[ancestor])
                current = parents[ancestor]
                depth += 1
            }
            guard current == nil else { continue }
            var deadline = limits.inheritedDue
            if let last = ceiling[item.id],
               deadline.map({ PlanPolicy.calendar.startOfDay(for: $0) > last }) ?? true {
                deadline = last
            }
            rows.append(Candidate(task: item, deadline: deadline, earliest: earliest))
        }
        candidates = rows
    }

    func matching(_ query: String) throws -> [Candidate] {
        try PlanPolicy.checkInput(query, "空档搜索", limit: PlanPolicy.maxTitle)
        let term = query.clean
        var matches = [Candidate]()
        for candidate in candidates {
            try Task.checkCancellation()
            guard term.isEmpty || candidate.task.title.localizedCaseInsensitiveContains(term) ||
                candidate.task.project?.fullName.localizedCaseInsensitiveContains(term) == true else { continue }
            matches.append(candidate)
            if matches.count == GanttDependencyChoices.pageSize { break }
        }
        return matches
    }

    func slots(for candidate: Candidate, asOf now: Date? = nil) throws -> [DateInterval] {
        guard candidates.contains(candidate) else { throw PlanArchivePolicy.stale }
        var task = candidate.task
        task.due = candidate.deadline
        try PlanPolicy.validateDate(now)
        let floor = [candidate.earliest, now].compactMap { $0 }.max()
        return try plan.slots(for: task, earliest: floor)
    }
}

/// Confirmation applies exactly the local item and time reviewed in the sheet.
/// Recompute against a fresh feed off the main thread before publishing.
struct GanttSlotApproval: Sendable {
    private static let reason = "确认甘特图空档排期"
    private let scope: GanttSlotChoices.Scope
    private let lags: GanttLagArchive.Snapshot
    private let before: PlanItem
    private let after: PlanItem
    private let start: Date

    init(_ row: GanttSlotChoices.Candidate, slot: DateInterval, asOf: Date,
         displayed: GanttSlotChoices, refreshed: GanttSlotChoices, now: Date) throws {
        let expected = displayed.scope
        guard expected == refreshed.scope, expected.zone == .current, asOf <= now,
              slot.start >= now, row.task.origin == .local, row.task.planned == nil,
              try displayed.slots(for: row, asOf: asOf).contains(slot),
              try refreshed.slots(for: row, asOf: now).contains(slot),
              let clock = PlanClock(date: slot.start, in: expected.zone),
              clock.exactDate(on: slot.start, in: expected.zone) == slot.start else {
            throw PlanArchivePolicy.stale
        }
        var updated = row.task
        updated.planned = PlanPolicy.calendar.startOfDay(for: slot.start)
        updated.plannedClock = clock
        try updated.validate()
        before = row.task
        after = updated
        start = slot.start
        scope = expected
        lags = displayed.lags
    }

    @MainActor func save(store: PlanStore, current: GanttSlotChoices.Scope, now: Date = .now) throws {
        try PlanPolicy.validateDate(now)
        guard !Task.isCancelled, scope == current, scope.zone == .current, start >= now,
              scope.input.version == store.generation else { throw PlanArchivePolicy.stale }
        try store.commitBatch([(before, after, Self.reason)], version: scope.input.version, checking: lags)
    }
}
