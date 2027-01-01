import Foundation
import IsleCore
import OSLog

/// A selection is tied to one plan revision. A minute override is an explicit
/// reservation for this pass, never a replacement estimate or an actual entry.
struct SmartBatchRequest: Identifiable, Equatable, Sendable {
    static let maximumCount = 32
    private static let selection = Problem("批量智能排期每次可选择 1 至 \(maximumCount) 项任务。")
    let id = UUID()
    let day: Date
    let version: UUID
    let selected: Set<UUID>
    var endExclusive: Date? = nil
    var minutes: [UUID: Int] = [:]
    let zone = TimeZone.current
    /// Includes future reservations. Never reuse the whole-task duration override for a split task.
    var remaining: [UUID: Int] = [:]
    /// A drop is an exact single-task reservation, not a hint for another time.
    var placement: Date? = nil
    /// A selected opening fixes the start of a single unsplit task. Never
    /// fall through to another opening or change its estimate to make it fit.
    var exactStart: Date? = nil
    private static let dropCount = 1
    private static let invalidDrop = Problem("仅可将一项分段任务补排到当前范围内尚未开始的整分钟时刻。")

    func range(now: Date) throws -> DateInterval {
        try Task.checkCancellation()
        guard !selected.isEmpty, selected.count <= Self.maximumCount else { throw Self.selection }
        guard minutes.count <= selected.count, remaining.count <= selected.count,
              minutes.allSatisfy({ selected.contains($0.key) && PlanCapacitySettings.estimatedRange.contains($0.value) }),
              remaining.allSatisfy({ selected.contains($0.key) && minutes[$0.key] == nil &&
                  PlanCapacitySettings.estimatedRange.contains($0.value) })
        else { throw PlanPolicy.invalid }
        try PlanPolicy.validateDate(now)
        try PlanPolicy.validateDate(day)
        try PlanPolicy.validateDate(endExclusive)
        guard zone == .current else { throw PlanArchivePolicy.stale }
        let calendar = PlanPolicy.calendar
        let first = calendar.startOfDay(for: max(day, now))
        guard let limit = calendar.date(byAdding: .day, value: GanttSlotPlan.horizon, to: first)
        else { throw PlanPolicy.invalid }
        if let stop = endExclusive, stop != calendar.startOfDay(for: stop) { throw PlanPolicy.invalid }
        let end = min(endExclusive ?? limit, limit)
        guard first < end else { throw PlanPolicy.invalid }
        try PlanPolicy.validateDate(first)
        try PlanPolicy.validateDate(end)
        if let placement {
            try PlanPolicy.validateDate(placement)
            guard selected.count == Self.dropCount, remaining.count == Self.dropCount,
                  placement >= max(first, now), placement < end,
                  PlanClock(date: placement, in: zone)?.exactDate(on: placement, in: zone) == placement
            else { throw Self.invalidDrop }
        }
        if let exactStart {
            try PlanPolicy.validateDate(exactStart)
            guard placement == nil, remaining.isEmpty, selected.count == Self.dropCount,
                  calendar.isDate(exactStart, inSameDayAs: day),
                  exactStart >= max(first, now), exactStart < end,
                  PlanClock(date: exactStart, in: zone)?.exactDate(on: day, in: zone) == exactStart
            else { throw PlanArchivePolicy.stale }
        }
        return DateInterval(start: first, end: end)
    }
}

/// Simulate one change at a time against the entire projected workspace.
/// A task's old slot is released only for its own search. If it cannot move,
/// every later row still sees that reservation, even when a filter hides it.
struct SmartBatchPlan: Sendable {
    private enum Rule {
        static let pinned = Problem("排期已固定，保留原时段。")
        static let active = Problem("当前排期已经开始，保留原时段。")
        static let duration = Problem("本次时长仅适用于未分段的纸屿和 Markdown 任务，且不能超过原估时。")
        static let stale = Problem("任务、可用时间或每日容量已变化，请重新预览后再确认。")
        static let expired = Problem("截止时间已过，保留原安排。")
        static let empty = Problem("可用时段和每日容量不足，无法在期限内排完。")
    }

    struct Row: Identifiable, Equatable, Sendable {
        var id: UUID { item.id }
        let item: PlanItem
        let slots: [DateInterval]
        let reason: String?
        let usedDefault: Bool
        var minutes: Int {
            slots.reduce(.zero) { $0 + Int($1.duration / GanttSlotPlan.secondsPerMinute) }
        }
    }

    struct Day: Identifiable, Equatable, Sendable {
        var id: Date { date }
        let date: Date
        let before: DayCapacitySummary
        let after: DayCapacitySummary
    }

    let request: SmartBatchRequest
    let range: DateInterval
    let rows: [Row]
    let days: [Day]
    let usedCalendar: Bool
    let lags: GanttLagArchive.Snapshot
    let receipts: CalendarSyncStore.Snapshot?
    var count: Int { changes.count }

    private let changes: [PlanItem]
    private let reference: Date
    private let firstReplacedStart: Date?
    private let usesOmni: Bool
    private let includesWeekends: Bool
    private let preferences: PlanPreferences
    private let projectOptions: [String: SmartSlotOptions]

    init(request: SmartBatchRequest, now: Date, feed: CalendarBusyFeed.Result, enabled: Bool, readable: Bool,
         items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences, dependencies: [PlanDependency],
         archive: GanttLagArchive, includeWeekends: Bool = false,
         projectOptions: [String: SmartSlotOptions] = [:], constraintCatalog: OmniCatalog? = nil) throws {
        let range = try request.range(now: now)
        guard items.count <= PlanPolicy.maxItems, dependencies.count <= PlanPolicy.maxDependencies,
              projectOptions.count <= request.selected.count
        else { throw PlanArchivePolicy.full }
        try preferences.validate()
        let scope = try preferences.workScope.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        let busy = try Self.checkedFeed(feed, range: range, enabled: enabled, readable: readable)
        let selected = try Self.candidates(request, in: items, catalog: catalog, preferences: preferences, now: now)
        let excluded = try PlannerOfflineOccupancy.excluded(items: items, catalog: catalog == nil ? constraintCatalog : nil)
        let projects = Set(selected.compactMap { items[$0.index].project?.id })
        for (key, options) in projectOptions {
            guard projects.contains(key) else { throw PlanPolicy.invalid }
            try options.validate()
        }
        let lags = try archive.read(version: request.version, items: items, dependencies: dependencies)
        // Another window can change a receipt without changing plans.json.
        // When calendar integration is off, an unreadable auxiliary file must
        // not prevent a local schedule. In that case no undo will be offered.
        let calendarStore = CalendarSyncStore(home: archive.home)
        let receipts = enabled ? try calendarStore.read() : try? calendarStore.read()
        var projected = items, changes = [PlanItem](), rows = [Row]()
        var firstReplacedStart: Date?
        for candidate in selected {
            try Task.checkCancellation()
            let item = items[candidate.index]
            let minutes = request.minutes[item.id]
            do {
                guard item.schedulePinned != true else { throw Rule.pinned }
                if let deadline = candidate.deadline, deadline <= max(now, range.start) { throw Rule.expired }
                var options = item.project.flatMap { projectOptions[$0.id] } ?? SmartSlotOptions()
                if let remainder = candidate.remainder {
                    let (slots, updated) = try remainder.propose(
                        range: range, now: now, feed: busy, enabled: enabled,
                        readable: readable, items: projected, catalog: catalog, preferences: preferences,
                        dependencies: dependencies, includeWeekends: includeWeekends, options: options,
                        checkedLags: lags, placement: request.placement, excludingStored: excluded)
                    projected[candidate.index] = updated
                    changes.append(updated)
                    rows.append(Row(item: item, slots: slots, reason: nil, usedDefault: false))
                    continue
                }
                guard item.scheduleParts == nil else { throw PlanArchivePolicy.editParts }
                let original = try MeetingSchedule.interval(for: item, catalog: catalog, settings: preferences.effectiveCapacity)
                if let original, original.start <= now, now < original.end { throw Rule.active }
                var single = SmartSlotRequest(item: item, day: request.day, version: request.version,
                                              minutes: minutes, endExclusive: range.end)
                if let start = request.exactStart {
                    single.after = PlanClock(date: start, in: request.zone)
                    options.mode = .continuous
                    options.period = .any
                }
                // Project preferences cannot enable splitting for a remote task
                // or invent a duration for a task with no explicit estimate.
                if options.mode == .split && (item.origin == .omniFocus || item.localRepeat != nil ||
                    (minutes ?? item.estimatedMinutes) == nil) {
                    options.mode = .continuous
                }
                let exact = minutes.map { $0 != item.estimatedMinutes || $0 < DayTimelineLayout.minBlockMinutes } ?? false
                let plan = try SmartSlotPlan(request: single, now: now, feed: busy, enabled: enabled,
                    readable: readable, items: projected, catalog: catalog, preferences: preferences,
                    dependencies: dependencies, archive: archive, includeWeekends: includeWeekends,
                    options: options, checkedLags: lags, exactReservation: exact, excludingStored: excluded)
                let (row, updated) = try Self.reservation(plan, item: item, exact: exact, now: now)
                if let start = request.exactStart, row.slots.first?.start != start { throw Rule.stale }
                // Only a successful move can displace the original reservation.
                if let start = original?.start, start > now {
                    firstReplacedStart = min(firstReplacedStart ?? start, start)
                }
                projected[candidate.index] = updated
                changes.append(updated)
                rows.append(row)
            } catch let error as Problem {
                rows.append(Row(item: item, slots: [], reason: error.message, usedDefault: false))
            }
        }
        try Task.checkCancellation()
        self.days = try Self.summaries(range: range, before: items, after: projected, version: request.version,
            now: now, catalog: catalog, preferences: preferences, dependencies: dependencies, busy: busy,
            excludingStored: excluded)
        try archive.check(lags)
        if let receipts { try calendarStore.check(receipts) }
        guard request.zone == .current else { throw Rule.stale }
        self.request = request
        self.range = range
        self.rows = rows
        self.changes = changes
        self.reference = now
        self.firstReplacedStart = firstReplacedStart
        self.usedCalendar = enabled
        self.usesOmni = catalog != nil
        self.includesWeekends = includeWeekends
        self.preferences = preferences
        self.projectOptions = projectOptions
        self.lags = lags
        self.receipts = receipts
        PlanArchivePolicy.log.debug("Batch schedule preview selected=\(rows.count), available=\(changes.count)")
    }

    /// The old reservation may start while the replacement is being confirmed.
    /// Check both clocks again under the archive lock, including after wake.
    func checkCommitTime(at now: Date) throws {
        try PlanPolicy.validateDate(now)
        guard reference <= now, firstReplacedStart.map({ now < $0 }) ?? true,
              rows.allSatisfy({ $0.slots.allSatisfy { $0.start >= now } }) else {
            PlanArchivePolicy.log.notice("Batch schedule crossed a reservation boundary")
            throw Rule.stale
        }
    }

    /// Rebuild the same selection on confirmation. A different selection must
    /// be previewed from scratch because removing a row restores its old slot.
    func updates(refreshed: Self, now: Date) throws -> [PlanItem] {
        try Task.checkCancellation()
        try refreshed.checkCommitTime(at: now)
        guard !changes.isEmpty, request == refreshed.request, request.zone == .current,
              reference <= refreshed.reference, firstReplacedStart == refreshed.firstReplacedStart, range == refreshed.range,
              usedCalendar == refreshed.usedCalendar, usesOmni == refreshed.usesOmni,
              includesWeekends == refreshed.includesWeekends, preferences == refreshed.preferences,
              projectOptions == refreshed.projectOptions,
              lags == refreshed.lags, receipts == refreshed.receipts,
              rows == refreshed.rows, days == refreshed.days else {
            PlanArchivePolicy.log.notice("Batch schedule recheck rejected")
            throw Rule.stale
        }
        PlanArchivePolicy.log.info("Batch schedule rechecked, changes=\(changes.count)")
        return changes
    }
}

private extension SmartBatchPlan {
    struct Candidate {
        let index: Int
        let deadline: Date?
        let priority: Int
        let flagged: Bool
        let weeklyGoal: Bool
        let minutes: Int
        let remainder: RemainingReservation?
        let id: UUID

        static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.deadline != rhs.deadline { return (lhs.deadline ?? .distantFuture) < (rhs.deadline ?? .distantFuture) }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.flagged != rhs.flagged { return lhs.flagged }
            if lhs.weeklyGoal != rhs.weeklyGoal { return lhs.weeklyGoal }
            // Long blocks have fewer valid placements. Stable identity breaks
            // ties independently of table order or Set iteration order.
            if lhs.minutes != rhs.minutes { return lhs.minutes > rhs.minutes }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    static func candidates(_ request: SmartBatchRequest, in items: [PlanItem], catalog: OmniCatalog?,
                           preferences: PlanPreferences, now: Date) throws -> [Candidate] {
        var records = [UUID: PlanItem](), identities = Set<UUID>()
        for item in items {
            try Task.checkCancellation()
            try item.validate()
            guard records.updateValue(item, forKey: item.id) == nil, identities.insert(item.reviewIdentity).inserted
            else { throw PlanArchivePolicy.invalidSync }
        }
        try catalog?.validate(items: items)
        let bounds = GanttDateBounds.Index(items: records, catalog: catalog)
        let calendar = PlanPolicy.calendar
        let goals = try ProjectWeeklyGoals.boosted(items: items, selected: request.selected,
            preferences: preferences, catalog: catalog, focus: request.day, now: now)
        var candidates = [Candidate]()
        for (index, item) in items.enumerated() where request.selected.contains(item.id) {
            try Task.checkCancellation()
            let override = request.minutes[item.id]
            if let override {
                guard item.origin != .omniFocus, item.scheduleParts == nil,
                      override <= (item.estimatedMinutes ?? PlanCapacitySettings.estimatedRange.upperBound)
                else { throw Rule.duration }
            }
            let limits = try bounds.resolve(item)
            let deadlines = try [item.due, limits.inheritedDue].compactMap { due -> Date? in
                guard let due, item.origin != .omniFocus, due == calendar.startOfDay(for: due) else { return due }
                guard let end = calendar.dateInterval(of: .day, for: due)?.end else { throw PlanPolicy.invalid }
                return end
            }
            let quadrant = preferences.quadrantConfig?.classify(item.tags).quadrant
            let rank = quadrant.flatMap { PlanQuadrant.allCases.firstIndex(of: $0) } ?? PlanQuadrant.allCases.count
            let remainder = try request.remaining[item.id].map {
                try RemainingReservation(item: item, remaining: $0, now: now)
            }
            let minutes = remainder?.minutes ?? override ?? PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
                ?? preferences.effectiveCapacity.defaultBlockMinutes
            candidates.append(Candidate(index: index, deadline: deadlines.min(), priority: rank,
                flagged: PlanTimeModel.isFlagged(item, catalog: catalog),
                weeklyGoal: item.project.map { goals.contains($0.id) } ?? false,
                minutes: minutes, remainder: remainder, id: item.id))
        }
        guard candidates.count == request.selected.count else { throw PlanArchivePolicy.stale }
        return candidates.sorted(by: Candidate.precedes)
    }

    static func checkedFeed(_ feed: CalendarBusyFeed.Result, range: DateInterval, enabled: Bool,
                            readable: Bool) throws -> CalendarBusyFeed.Result {
        guard enabled else { return .init(status: .off) }
        guard readable, feed.status == .ready else {
            let status: CalendarBusyFeed.Status = readable ? feed.status : .denied
            throw Problem(status.warning ?? MeetingSchedule.unknown)
        }
        guard feed.spans.count <= GanttSlotPlan.maxEvents else { throw MeetingSchedule.unavailable }
        let spans = try feed.spans.compactMap { event -> CalendarBusySpan? in
            try Task.checkCancellation()
            try PlanPolicy.validateDate(event.start)
            try PlanPolicy.validateDate(event.end)
            guard event.start < event.end else { throw MeetingSchedule.unavailable }
            guard !event.displayOnly, !event.isAllDay, event.start < range.end, event.end > range.start else { return nil }
            return .init(start: max(event.start, range.start), end: min(event.end, range.end), isAllDay: false)
        }
        return .init(status: .ready, spans: spans)
    }

    static func reservation(_ plan: SmartSlotPlan, item: PlanItem, exact: Bool, now: Date) throws -> (Row, PlanItem) {
        var updated = item
        let slots: [DateInterval]
        let calendar = PlanPolicy.calendar
        if let first = plan.slots.first {
            let day = calendar.startOfDay(for: first.start)
            guard let clock = PlanClock(date: first.start, in: calendar.timeZone),
                  clock.exactDate(on: day, in: calendar.timeZone) == first.start else { throw Rule.stale }
            if exact {
                // A shorter reservation must not shrink the original estimate.
                let part = PlanSchedulePart(day: day, clock: clock, minutes: plan.minutes)
                guard try part.interval() == first else { throw Rule.stale }
                try updated.setScheduleParts([part])
            } else {
                updated.planned = day
                updated.plannedClock = clock
            }
            slots = [first]
        } else if let split = plan.splitChoices.first {
            slots = split.slots
            // Only project reservations into this immutable preview. The entire
            // batch is independently rebuilt on confirmation before updates().
            updated = try plan.splitProposal(for: split, refreshed: plan, now: now)
        } else {
            if let reason = plan.explanation { throw Problem(reason) }
            throw Rule.empty
        }
        guard updated.estimatedMinutes == item.estimatedMinutes else { throw Rule.stale }
        if let prior = item.planned, let first = updated.scheduleParts?.first,
           prior != first.day, calendar.isDate(prior, inSameDayAs: first.day) { throw PlanArchivePolicy.partZone }
        try updated.validate()
        return (Row(item: item, slots: slots, reason: nil, usedDefault: plan.usedDefault), updated)
    }

    static func summaries(range: DateInterval, before: [PlanItem], after: [PlanItem], version: UUID,
                          now: Date, catalog: OmniCatalog?, preferences: PlanPreferences,
                          dependencies: [PlanDependency], busy: CalendarBusyFeed.Result,
                          excludingStored: Set<UUID>) throws -> [Day] {
        // Pending dependencies and tasks hidden by the UI still reserve time.
        // Scope membership is unchanged. Parent occupancy is recomputed from
        // each schedule, including a child's first independent reservation.
        let board = try TaskBoardScope(items: before, catalog: catalog, version: version, enabled: catalog != nil,
            preferences: preferences, dependencies: dependencies, now: now)
        func capacity(_ source: [PlanItem]) throws -> [DayCapacitySummary] {
            let occupied = try board.occupiedTasks(excluding: nil, items: source, catalog: catalog,
                                                   preferences: preferences, excludingStored: excludingStored)
            let enabled = busy.status == .ready
            return try GanttSlotPlan(range: range, now: now, settings: preferences.effectiveCapacity, feed: busy,
                enabled: enabled, readable: enabled, scheduled: occupied, catalog: catalog,
                meetingBudget: .civilDay, capacityOnly: true).capacitySummaries
        }
        let original = try capacity(before)
        try Task.checkCancellation()
        let projected = try capacity(after)
        guard original.count == projected.count else { throw PlanPolicy.invalid }
        return try zip(original, projected).map { before, after in
            guard before.date == after.date else { throw PlanPolicy.invalid }
            return Day(date: before.date, before: before, after: after)
        }
    }
}
