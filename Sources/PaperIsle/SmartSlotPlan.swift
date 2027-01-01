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
    /// An optional civil-day ceiling for a bounded batch (e.g. next week).
    var endExclusive: Date? = nil
    var partID: UUID? = nil

    func range(now: Date) throws -> DateInterval {
        try PlanPolicy.validateDate(day)
        try PlanPolicy.validateDate(now)
        try after?.validate()
        try item.validate()
        guard item.schedulePinned != true else { throw Self.pinned }
        guard item.scheduleParts == nil && partID == nil else { throw Self.editParts }
        if let minutes, !PlanCapacitySettings.estimatedRange.contains(minutes) { throw PlanPolicy.invalid }
        guard zone == .current else { throw PlanArchivePolicy.stale }
        let calendar = PlanPolicy.calendar
        let first = calendar.startOfDay(for: max(day, now))
        guard let limit = calendar.date(byAdding: .day, value: GanttSlotPlan.horizon, to: first),
              limit > first else { throw PlanPolicy.invalid }
        try PlanPolicy.validateDate(endExclusive)
        if let endExclusive {
            guard endExclusive == calendar.startOfDay(for: endExclusive),
                  endExclusive > first else { throw PlanPolicy.invalid }
        }
        let end = min(limit, endExclusive ?? limit)
        try PlanPolicy.validateDate(end)
        return DateInterval(start: first, end: end)
    }

    private static let editParts = Problem("已分段的任务请在任务详情中逐段调整。")
    private static let pinned = Problem("排期已固定，请先解除固定。")
}

struct SmartSlotPlan: Sendable {
    enum Rule {
        static let singleDay = 1
        static let minimumParts = 2
        static let maxPath = PlanPolicy.maxDepth + 1
        static let midpointDivisor: TimeInterval = 2
        static let unavailable = Problem("只能安排当前范围内可执行、未完成且不重复的末级任务。")
        static let dependency = Problem("前置任务未完成、后续安排冲突或相关任务不可用，暂时不能排期。")
        static let tooLong = Problem("跨日工期任务和里程碑无法使用智能排期。OmniFocus 任务需要在一天内排完。")
        static let stale = Problem("计划、时段或日历已变化，未执行排期。请刷新后重新选择。")
    }

    let range: DateInterval
    let minutes: Int
    let usedDefault: Bool
    let usedCalendar: Bool
    let hasFloatingWork: Bool
    let hasDefaultBlocks: Bool
    let slots: [DateInterval]
    let split: Split?
    let balanced: Split?
    let options: SmartSlotOptions
    let explanation: String?
    let lags: GanttLagArchive.Snapshot
    private let request: SmartSlotRequest
    private let reference: Date
    private let includesWeekends: Bool
    private let usesOmni: Bool
    private let settings: PlanCapacitySettings
    private let workScope: PlanWorkScope
    private let days: [GanttSlotPlan.Day]
    private let window: Window
    private let exactReservation: Bool

    init(request: SmartSlotRequest, now: Date, feed: CalendarBusyFeed.Result,
         enabled: Bool, readable: Bool, items: [PlanItem], catalog: OmniCatalog?,
         preferences: PlanPreferences, dependencies: [PlanDependency], archive: GanttLagArchive,
         includeWeekends: Bool = false, options: SmartSlotOptions = .init(),
         checkedLags: GanttLagArchive.Snapshot? = nil, exactReservation: Bool = false,
         excludingStored: Set<UUID> = []) throws {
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
        let canSplit = estimate != nil && item.localRepeat == nil && (item.origin == .local || item.origin == .markdown)
        // An explicit batch reservation is stored as one or more parts.
        // Parts use their exact duration, even below the grid's display minimum.
        if exactReservation {
            guard item.localRepeat == nil else { throw LocalRepeatPolicy.invalid }
            guard canSplit, let requested = request.minutes,
                  requested <= (prior ?? PlanCapacitySettings.estimatedRange.upperBound) else {
                throw PlanPolicy.invalid
            }
        }
        try options.validate()
        guard canSplit || options.mode != .split else { throw SmartSlotOptions.unsplittable }
        guard !GanttScheduleSpan.isMilestone(item, settings: settings),
              (item.durationDays ?? Rule.singleDay) == Rule.singleDay,
              canSplit || minutes <= settings.dailyWorkMinutes else { throw Rule.tooLong }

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
        // A batch reads and validates the lag archive once for its immutable
        // version and checks the same snapshot again before committing.
        let lags = try checkedLags ?? archive.read(version: request.version, items: items, dependencies: dependencies)
        guard lags.version == request.version else { throw GanttLagPolicy.stale }
        let window = try Self.constrained(limits, item: item, records: records, catalog: catalog,
                                          dependencies: dependencies, lags: lags, preferences: preferences)
        let occupied = try board.occupiedTasks(excluding: item.id, items: items, catalog: catalog,
                                               preferences: preferences, excludingStored: excludingStored)
        let plan = try GanttSlotPlan(range: range, now: now, settings: settings, feed: feed,
            enabled: enabled, readable: readable, scheduled: occupied, catalog: catalog,
            includeWeekends: includeWeekends, meetingBudget: .civilDay)
        let existing = try MeetingSchedule.interval(for: item, catalog: catalog, settings: settings)
        let unchanged = request.minutes == nil || request.minutes == prior
        let reserved = exactReservation ? minutes : max(minutes, DayTimelineLayout.minBlockMinutes)
        let choices = try Self.choices(days: plan.days, minutes: minutes, reserved: reserved, window: window, now: now,
            excluding: unchanged ? existing?.start : nil, canSplit: canSplit, options: options)
        self.slots = choices.singles
        self.split = choices.early
        self.balanced = choices.balanced
        self.explanation = choices.explanation
        self.options = options
        self.days = plan.days
        self.window = window
        self.exactReservation = exactReservation
        self.range = range
        self.request = request
        self.reference = now
        self.includesWeekends = includeWeekends
        self.usesOmni = catalog != nil
        self.settings = settings
        self.workScope = preferences.workScope
        self.minutes = minutes
        self.usedDefault = estimate == nil
        self.usedCalendar = plan.usedCalendar
        self.hasFloatingWork = plan.hasFloatingWork
        self.hasDefaultBlocks = plan.hasDefaultBlocks
        self.lags = lags
    }

    /// Bounds can cross when a task is overdue. Never construct an inverted DateInterval.
    struct Window: Sendable {
        var start: Date
        var end: Date
    }

    static func limits(_ request: SmartSlotRequest, range: DateInterval, bounds: GanttDateBounds,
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
    static func constrained(_ limits: Window, item: PlanItem, records: [UUID: PlanItem],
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
    static func recommend(_ days: [GanttSlotPlan.Day], reserved: Int, window: Window, now: Date,
                                  excluding original: Date?) throws -> [DateInterval] {
        let minute = GanttSlotPlan.secondsPerMinute
        let duration = TimeInterval(reserved) * minute
        let step = TimeInterval(DayTimelineLayout.snapMinutes) * minute
        let zone = TimeZone.current
        var choices = [DateInterval]()
        var alternatives = [DateInterval]()
        for day in days where day.availableMinutes >= reserved {
            try Task.checkCancellation()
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
                    } else if choices.last != slot && alternatives.last != slot &&
                              alternatives.count < GanttSlotPlan.resultLimit {
                        alternatives.append(slot)
                    }
                    if choices.count == GanttSlotPlan.resultLimit { break }
                }
                if choices.count == GanttSlotPlan.resultLimit { break }
            }
            if choices.count == GanttSlotPlan.resultLimit { break }
        }
        choices.append(contentsOf: alternatives.prefix(GanttSlotPlan.resultLimit - choices.count))
        return choices.sorted { $0.start < $1.start }
    }

    private func recheck(_ refreshed: Self, start: Date, now: Date) throws {
        try PlanPolicy.validateDate(now)
        guard request == refreshed.request, request.zone == .current, range == refreshed.range,
              usedCalendar == refreshed.usedCalendar, usesOmni == refreshed.usesOmni,
              includesWeekends == refreshed.includesWeekends, settings == refreshed.settings, options == refreshed.options,
              exactReservation == refreshed.exactReservation,
              minutes == refreshed.minutes, workScope == refreshed.workScope, lags == refreshed.lags,
              reference <= refreshed.reference, refreshed.reference <= now, now <= start else { throw Rule.stale }
    }

    func proposal(for slot: DateInterval, refreshed: Self, now: Date) throws -> DayTimelineTimeProposal {
        try recheck(refreshed, start: slot.start, now: now)
        guard !exactReservation, slots.contains(slot), refreshed.fits([slot]),
              let clock = PlanClock(date: slot.start, in: request.zone),
              clock.exactDate(on: slot.start, in: request.zone) == slot.start else { throw Rule.stale }
        return DayTimelineTimeProposal(item: request.item, targetDay: PlanPolicy.calendar.startOfDay(for: slot.start),
            targetClock: clock, targetEstimatedMinutes: request.minutes, version: request.version,
            checkedLags: refreshed.lags)
    }

    func splitProposal(refreshed: Self, now: Date) throws -> PlanItem {
        guard let split else { throw Rule.stale }
        return try splitProposal(for: split, refreshed: refreshed, now: now)
    }

    func splitProposal(for split: Split, refreshed: Self, now: Date) throws -> PlanItem {
        guard split.canCommit, split == self.split || split == balanced,
              let first = split.slots.first else { throw Rule.stale }
        try recheck(refreshed, start: first.start, now: now)
        guard refreshed.fits(split.slots) else { throw Rule.stale }
        // Stable identities are created only after every displayed interval
        // has survived a fresh search. The task itself keeps a single history.
        let parts = try split.slots.map { slot -> PlanSchedulePart in
            guard let clock = PlanClock(date: slot.start, in: request.zone),
                  let duration = Int(exactly: slot.duration / GanttSlotPlan.secondsPerMinute)
            else { throw Rule.stale }
            let part = PlanSchedulePart(day: PlanPolicy.calendar.startOfDay(for: slot.start),
                                        clock: clock, minutes: duration)
            guard try part.interval() == slot else { throw Rule.stale }
            return part
        }
        var updated = request.item
        if !exactReservation { updated.estimatedMinutes = minutes }
        try updated.setScheduleParts(parts)
        guard updated.scheduledPartMinutes == minutes else { throw Rule.stale }
        try updated.validate()
        return updated
    }

    /// A new earlier gap can demote an approved slot without making it
    /// invalid. Check the original intervals against the fresh constraints,
    /// including the combined load of multiple parts on the same day.
    private func fits(_ slots: [DateInterval]) -> Bool {
        var spent = [Int: Int]()
        for slot in slots {
            guard window.start <= slot.start, slot.end <= window.end,
                  let minutes = Int(exactly: slot.duration / GanttSlotPlan.secondsPerMinute),
                  let index = days.firstIndex(where: { day in
                      day.gaps.contains { $0.start <= slot.start && slot.end <= $0.end }
                  }) else { return false }
            spent[index, default: .zero] += minutes
            guard spent[index, default: .zero] <= days[index].availableMinutes else { return false }
        }
        return true
    }
}

extension SmartSlotPlan {
    /// Incomplete coverage is informational. No subset of a suggestion can
    /// be saved by the smart scheduler.
    struct Split: Equatable, Sendable {
        let slots: [DateInterval]
        let remainingMinutes: Int
        var canCommit: Bool { remainingMinutes == .zero && slots.count >= Rule.minimumParts }
    }

    struct Room {
        let start: Date
        var minutes: Int

        static func longestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
            lhs.minutes == rhs.minutes ? lhs.start < rhs.start : lhs.minutes > rhs.minutes
        }

        init?(_ gap: DateInterval, within window: Window) {
            let minute = GanttSlotPlan.secondsPerMinute
            let lower = max(window.start, gap.start).timeIntervalSinceReferenceDate
            let upper = min(window.end, gap.end).timeIntervalSinceReferenceDate
            let start = Date(timeIntervalSinceReferenceDate: ceil(lower / minute) * minute)
            let end = Date(timeIntervalSinceReferenceDate: floor(upper / minute) * minute)
            let zone = TimeZone.current
            guard start < end, zone.secondsFromGMT(for: start) == zone.secondsFromGMT(for: end),
                  PlanClock(date: start, in: zone)?.exactDate(on: start, in: zone) == start,
                  PlanClock(date: end, in: zone)?.exactDate(on: end, in: zone) == end,
                  let minutes = Int(exactly: end.timeIntervalSince(start) / minute),
                  PlanSchedulePart.minutesRange.contains(minutes) else { return nil }
            self.start = start
            self.minutes = minutes
        }
    }

    /// Prefer an early finish. Within a daily budget the largest gaps give
    /// the most minutes for each part. Keep only the largest allowed number
    /// across days so early short gaps cannot displace a later usable block.
    static func recommendSplit(_ days: [GanttSlotPlan.Day], minutes: Int, window: Window,
                                       earliestSingle: DateInterval?) throws -> Split? {
        let limit = PlanSchedulePart.maximumCount
        var rooms = [Room]()
        var available = Int.zero
        for day in days {
            var today = [Room]()
            var free = Int.zero
            for gap in day.gaps {
                try Task.checkCancellation()
                guard var room = Room(gap, within: window) else { continue }
                let needed = minutes - available - min(free, day.availableMinutes)
                if let single = earliestSingle, room.start >= single.start {
                    // An extra choice only helps if it can finish earlier.
                    guard needed > .zero, needed < minutes else { break }
                    room.minutes = min(room.minutes, needed)
                }
                today.append(room)
                free += room.minutes
                if available + min(free, day.availableMinutes) >= minutes && rooms.count + today.count <= limit {
                    break
                }
            }
            var budget = day.availableMinutes
            for var room in today.sorted(by: Room.longestFirst).prefix(limit) {
                guard budget > .zero else { break }
                room.minutes = min(room.minutes, budget)
                rooms.append(room)
                budget -= room.minutes
            }
            rooms = Array(rooms.sorted(by: Room.longestFirst).prefix(limit))
            available = rooms.reduce(.zero) { $0 + $1.minutes }
            if available >= minutes { break }
        }
        if earliestSingle != nil && available < minutes { return nil }
        var selected = [Room]()
        var remaining = minutes
        for room in rooms where remaining > .zero {
            selected.append(room)
            remaining -= min(remaining, room.minutes)
        }
        if remaining == .zero && selected.count < Rule.minimumParts { return nil }
        // Avoid a one-minute tail when a preceding part can give it time.
        var reserve = selected.reduce(.zero) { $0 + min($1.minutes, DayTimelineLayout.minBlockMinutes) }
        var unallocated = minutes
        var slots = [DateInterval]()
        for room in selected.sorted(by: { $0.start < $1.start }) {
            reserve -= min(room.minutes, DayTimelineLayout.minBlockMinutes)
            let take = min(room.minutes, max(PlanSchedulePart.minutesRange.lowerBound, unallocated - reserve))
            slots.append(DateInterval(start: room.start, duration: TimeInterval(take) * GanttSlotPlan.secondsPerMinute))
            unallocated -= take
        }
        if let single = earliestSingle, let last = slots.last, last.end >= single.end { return nil }
        return Split(slots: slots, remainingMinutes: remaining)
    }
}
