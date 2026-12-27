import Foundation
import IsleCore

/// Anchor a search to the original task and archive revision. A drag can
/// supply a new duration and earliest acceptable wall-clock time.
struct SmartSlotRequest: Identifiable, Equatable, Sendable {
    let id = UUID()
    let item: PlanItem
    let day: Date
    let version: UUID
    var minutes: Int?
    var after: PlanClock?
    let zone = TimeZone.current

    func range(now: Date) throws -> DateInterval {
        try PlanPolicy.validateDate(day)
        try PlanPolicy.validateDate(now)
        try after?.validate()
        try item.validate()
        if let minutes, !PlanCapacitySettings.estimatedRange.contains(minutes) { throw PlanPolicy.invalid }
        guard zone == .current else { throw PlanArchivePolicy.stale }
        let calendar = PlanPolicy.calendar
        let first = calendar.startOfDay(for: max(day, now))
        guard let end = calendar.date(byAdding: .day, value: GanttSlotPlan.horizon, to: first),
              end > first else { throw PlanPolicy.invalid }
        try PlanPolicy.validateDate(end)
        return DateInterval(start: first, end: end)
    }
}

struct SmartSlotPlan: Sendable {
    private enum Rule {
        static let singleDay = 1
        static let maxPath = PlanPolicy.maxDepth + 1
        static let midpointDivisor: TimeInterval = 2
        static let unavailable = Problem("只能安排当前范围内可执行、未完成且不重复的末级任务。")
        static let dependency = Problem("前置任务未完成、后续安排冲突或相关任务不可用，暂时不能排期。")
        static let tooLong = Problem("请为单日任务选择空档。跨日任务、里程碑或超过每日容量的任务无法一次排入。")
        static let stale = Problem("计划、时段或日历已变化，未执行排期。请刷新后重新选择。")
    }

    let range: DateInterval
    let minutes: Int
    let usedDefault: Bool
    let usedCalendar: Bool
    let hasFloatingWork: Bool
    let hasDefaultBlocks: Bool
    let slots: [DateInterval]
    let lags: GanttLagArchive.Snapshot
    private let request: SmartSlotRequest
    private let reference: Date
    private let includesWeekends: Bool
    private let usesOmni: Bool
    private let settings: PlanCapacitySettings

    init(request: SmartSlotRequest, now: Date, feed: CalendarBusyFeed.Result,
         enabled: Bool, readable: Bool, items: [PlanItem], catalog: OmniCatalog?,
         preferences: PlanPreferences, dependencies: [PlanDependency], archive: GanttLagArchive,
         includeWeekends: Bool = false) throws {
        try Task.checkCancellation()
        let range = try request.range(now: now)
        guard items.count <= PlanPolicy.maxItems, dependencies.count <= PlanPolicy.maxDependencies else {
            throw PlanArchivePolicy.full
        }
        if enabled && (!readable || feed.status != .ready) {
            let status: CalendarBusyFeed.Status = readable ? feed.status : .denied
            throw Problem(status.warning ?? MeetingSchedule.unknown)
        }
        try preferences.validate()
        let settings = preferences.effectiveCapacity, item = request.item
        let prior = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
        let estimate = request.minutes ?? prior
        let desired = estimate ?? settings.defaultBlockMinutes
        // OmniFocus lets the user write only the clock. The original duration
        // still needs to fit if they decline to update the estimate.
        let minutes = item.origin == .omniFocus ? max(desired, prior ?? settings.defaultBlockMinutes) : desired
        guard PlanCapacitySettings.estimatedRange.contains(minutes) else { throw PlanPolicy.invalid }
        guard !GanttScheduleSpan.isMilestone(item, settings: settings),
              (item.durationDays ?? Rule.singleDay) == Rule.singleDay,
              minutes <= settings.dailyWorkMinutes else { throw Rule.tooLong }

        var records = [UUID: PlanItem]()
        for row in items {
            try Task.checkCancellation()
            guard records.updateValue(row, forKey: row.id) == nil else { throw PlanArchivePolicy.invalidSync }
        }
        guard records[item.id] == item else { throw PlanArchivePolicy.stale }
        let bounds = try GanttDateBounds.Index(items: records, catalog: catalog).resolve(item)
        let limits = try Self.limits(request, range: range, bounds: bounds, now: now)
        // Test readiness at the first eligible instant so that a future defer
        // date neither masks a blocked ancestor nor disqualifies later gaps.
        let board = try TaskBoardScope(items: items, catalog: catalog, version: request.version,
            enabled: catalog != nil, preferences: preferences, dependencies: dependencies, now: limits.start)
        guard let card = board.cards[item.reviewIdentity], card.item == item,
              GanttMove.Access(catalog: catalog, items: items).canSchedule(item) else { throw Rule.unavailable }
        guard card.action == .ready else { throw Rule.dependency }
        let lags = try archive.read(version: request.version, items: items, dependencies: dependencies)
        let window = try Self.constrained(limits, item: item, records: records, catalog: catalog,
                                          dependencies: dependencies, lags: lags, preferences: preferences)
        let occupied = try board.occupiedTasks(excluding: item.id, items: items, catalog: catalog,
                                               preferences: preferences)
        let plan = try GanttSlotPlan(range: range, now: now, settings: settings, feed: feed,
            enabled: enabled, readable: readable, scheduled: occupied, catalog: catalog,
            includeWeekends: includeWeekends, meetingBudget: .civilDay)
        let existing = try MeetingSchedule.interval(for: item, catalog: catalog, settings: settings)
        let unchanged = request.minutes == nil || request.minutes == prior
        self.slots = try Self.recommend(plan, minutes: minutes, window: window, now: now,
                                        excluding: unchanged ? existing?.start : nil)
        self.range = range
        self.request = request
        self.reference = now
        self.includesWeekends = includeWeekends
        self.usesOmni = catalog != nil
        self.settings = settings
        self.minutes = minutes
        self.usedDefault = estimate == nil
        self.usedCalendar = plan.usedCalendar
        self.hasFloatingWork = plan.hasFloatingWork
        self.hasDefaultBlocks = plan.hasDefaultBlocks
        self.lags = lags
    }

    /// Bounds can cross when a task is overdue. Never construct an inverted DateInterval.
    private struct Window {
        var start: Date
        var end: Date
    }

    private static func limits(_ request: SmartSlotRequest, range: DateInterval, bounds: GanttDateBounds,
                               now: Date) throws -> Window {
        let calendar = PlanPolicy.calendar
        var start = max(range.start, now, bounds.deferred ?? range.start)
        if let after = request.after {
            guard let anchor = after.exactDate(on: request.day, in: request.zone) else {
                throw GanttDateBounds.invalidClock
            }
            start = max(start, anchor)
        }
        var end = range.end
        for due in [request.item.due, bounds.inheritedDue].compactMap({ $0 }) {
            try PlanPolicy.validateDate(due)
            if request.item.origin != .omniFocus && due == calendar.startOfDay(for: due) {
                guard let day = calendar.dateInterval(of: .day, for: due) else { throw PlanPolicy.invalid }
                end = min(end, day.end)
            } else {
                end = min(end, due)
            }
        }
        return Window(start: start, end: end)
    }

    /// Explicit finish-to-start lags apply to each ancestor. A scheduled
    /// successor bounds this move and is never pushed silently.
    private static func constrained(_ limits: Window, item: PlanItem, records: [UUID: PlanItem],
                                    catalog: OmniCatalog?, dependencies: [PlanDependency],
                                    lags: GanttLagArchive.Snapshot, preferences: PlanPreferences) throws -> Window {
        let graph = GanttDependencyGraph(items: Array(records.values), catalog: catalog, explicit: dependencies)
        guard graph.orderedNodes() != nil else { throw PlanDependencyValidator.cycle }
        let work = try preferences.workScope.resolve(catalog: catalog)
        let calendar = PlanPolicy.calendar
        var remote = [String: UUID]()
        for node in records.values where !node.missing {
            if let id = node.remoteID { remote[id] = node.id }
        }
        var window = limits
        var current: PlanItem? = item, seen = Set<UUID>()
        while let node = current {
            try Task.checkCancellation()
            guard seen.insert(node.id).inserted, seen.count <= Rule.maxPath else {
                throw PlanPolicy.invalid
            }
            for edge in graph.incoming[node.id] ?? [] {
                guard let from = records[edge.predecessorID], work.includes(from),
                      from.origin != .omniFocus || catalog != nil, from.status == .done else { throw Rule.dependency }
                if let key = edge.explicitID {
                    guard let date = from.completed,
                          let earliest = GanttLagPolicy.earliest(after: date, days: lags.days[key] ?? .zero,
                                                                 calendar: calendar) else { throw Rule.dependency }
                    window.start = max(window.start, earliest)
                }
            }
            for edge in graph.outgoing[node.id] ?? [] {
                guard let next = records[edge.successorID], work.includes(next),
                      next.origin != .omniFocus || catalog != nil, next.status != .done else { throw Rule.dependency }
                guard let planned = next.planned else { continue }
                let lag = edge.explicitID.flatMap { lags.days[$0] } ?? .zero
                guard let stop = calendar.date(byAdding: .day, value: -lag, to: calendar.startOfDay(for: planned))
                else { throw PlanPolicy.invalid }
                window.end = min(window.end, stop)
            }
            let parent = node.localParentID ?? node.remoteID.flatMap { catalog?.parents[$0] }.flatMap { remote[$0] }
            current = parent.flatMap { records[$0] }
        }
        return window
    }

    /// Offer the earliest start in each free stretch first. On a mostly
    /// empty day spread the remaining alternatives across the stretch.
    private static func recommend(_ plan: GanttSlotPlan, minutes: Int, window: Window, now: Date,
                                  excluding original: Date?) throws -> [DateInterval] {
        let reserved = max(minutes, DayTimelineLayout.minBlockMinutes)
        let minute = GanttSlotPlan.secondsPerMinute
        let duration = TimeInterval(reserved) * minute
        let step = TimeInterval(DayTimelineLayout.snapMinutes) * minute
        let zone = TimeZone.current
        var choices = [DateInterval]()
        for day in plan.days where day.availableMinutes >= reserved {
            try Task.checkCancellation()
            var alternatives = [DateInterval]()
            for gap in day.gaps {
                let available = max(gap.start, window.start)
                let lower = available.timeIntervalSinceReferenceDate
                let upper = min(gap.end, window.end).timeIntervalSinceReferenceDate - duration
                let last = floor(upper / minute) * minute
                // A gap already in progress should not expire while the user
                // reads it. Keep exact-minute starts for short or future gaps.
                let snapped = ceil(lower / step) * step
                let first = available == now && snapped <= last ? snapped : ceil(lower / minute) * minute
                guard first <= last else { continue }
                let middle = first + floor((last - first) / (step * Rule.midpointDivisor)) * step
                var offered = false
                for offset in [first, middle, last] {
                    let start = Date(timeIntervalSinceReferenceDate: offset)
                    let end = start.addingTimeInterval(duration)
                    guard start != original,
                          PlanClock(date: start, in: zone)?.exactDate(on: start, in: zone) == start,
                          PlanClock(date: end, in: zone)?.exactDate(on: end, in: zone) == end,
                          zone.secondsFromGMT(for: start) == zone.secondsFromGMT(for: end) else { continue }
                    let slot = DateInterval(start: start, end: end)
                    if !offered {
                        choices.append(slot)
                        offered = true
                    } else if choices.last != slot && alternatives.last != slot {
                        alternatives.append(slot)
                    }
                    if choices.count == GanttSlotPlan.resultLimit { break }
                }
                if choices.count == GanttSlotPlan.resultLimit { break }
            }
            choices.append(contentsOf: alternatives.prefix(GanttSlotPlan.resultLimit - choices.count))
            if choices.count == GanttSlotPlan.resultLimit { break }
        }
        return choices.sorted { $0.start < $1.start }
    }

    func proposal(for slot: DateInterval, refreshed: Self, now: Date) throws -> DayTimelineTimeProposal {
        try PlanPolicy.validateDate(now)
        guard request == refreshed.request, request.zone == .current, range == refreshed.range,
              usedCalendar == refreshed.usedCalendar, usesOmni == refreshed.usesOmni,
              includesWeekends == refreshed.includesWeekends, settings == refreshed.settings,
              minutes == refreshed.minutes, lags.days == refreshed.lags.days,
              reference <= refreshed.reference, refreshed.reference <= now, now <= slot.start,
              slots.contains(slot), refreshed.slots.contains(slot),
              let clock = PlanClock(date: slot.start, in: request.zone),
              clock.exactDate(on: slot.start, in: request.zone) == slot.start else { throw Rule.stale }
        return DayTimelineTimeProposal(item: request.item, targetDay: PlanPolicy.calendar.startOfDay(for: slot.start),
            targetClock: clock, targetEstimatedMinutes: request.minutes, version: request.version,
            checkedLags: refreshed.lags)
    }
}
