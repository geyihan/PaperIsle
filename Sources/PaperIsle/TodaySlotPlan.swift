import Foundation
import IsleCore

/// Suggestions are scoped like Today's rows, but without the date predicate:
/// an unplanned task is often the best fit for an opening.
struct TodaySlotPlan: Sendable {
    private enum Rule {
        static let single = 1
        static let changed = Problem("空档、任务或日程已变化，请重新选择。")
    }

    struct Scope: Equatable, Sendable {
        let version: UUID
        let enabled: Bool
        let pending: Bool
        let filter: OmniTodayIndex.Filter
        let origin: PlanOrigin?
        let zone = TimeZone.current
    }

    struct Candidate: Identifiable, Sendable, Equatable {
        var id: UUID { item.reviewIdentity }
        let item: PlanItem
        let minutes: Int
        let unreserved: Int?
        let future: Int
        let due: Date?
        let priority: PlanQuadrant?
        let idleDays: Int?
        var remainder: PlanRemainder? = nil

        var originalSlot: DateInterval? = nil
        var canShorten: Bool { originalSlot == nil && item.origin != .omniFocus && unreserved != nil }
        var partial: Bool { unreserved.map { $0 > minutes } == true }
        func duration(_ text: String) -> Int? {
            guard text.utf8.count <= String(PlanClock.minutesPerDay).count,
                  text.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let amount = Int(text), PlanSchedulePart.minutesRange.contains(amount),
                  amount <= minutes, amount == minutes || canShorten else { return nil }
            return amount
        }

        private var rank: Int {
            priority.flatMap { PlanQuadrant.allCases.firstIndex(of: $0) } ?? PlanQuadrant.allCases.count
        }

        static func earlier(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.due != rhs.due { return (lhs.due ?? .distantFuture) < (rhs.due ?? .distantFuture) }
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            let leftIdle = lhs.idleDays ?? .zero, rightIdle = rhs.idleDays ?? .zero
            if leftIdle != rightIdle { return leftIdle > rightIdle }
            if lhs.partial != rhs.partial { return !lhs.partial }
            if lhs.minutes != rhs.minutes { return lhs.minutes > rhs.minutes }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    struct Snapshot: Sendable {
        let items: [PlanItem]
        let catalog: OmniCatalog?
        let preferences: PlanPreferences
        let dependencies: [PlanDependency]
        let feed: CalendarBusyFeed.Result
        let includeCalendar: Bool
        let readable: Bool
    }

    let scope: Scope
    let opening: DateInterval
    let candidates: [Candidate]
    private let reference: Date
    private let day: DateInterval

    init(opening: DateInterval, scope: Scope, snapshot: Snapshot, now: Date, moving: UUID? = nil) throws {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        try PlanPolicy.validateDate(opening.start)
        try PlanPolicy.validateDate(opening.end)
        guard scope.zone == .current, opening.start >= now, opening.end > opening.start,
              snapshot.items.count <= PlanPolicy.maxItems, snapshot.dependencies.count <= PlanPolicy.maxDependencies
        else { throw Rule.changed }
        let availability = try TodayAvailability(items: snapshot.items, catalog: snapshot.catalog, enabled: scope.enabled,
            preferences: snapshot.preferences, dependencies: snapshot.dependencies, version: scope.version, now: now,
            feed: snapshot.feed, includeCalendar: snapshot.includeCalendar, readable: snapshot.readable)
        guard let clock = PlanClock(date: opening.start), clock.exactDate(on: now) == opening.start,
              opening.end <= availability.range.end,
              let room = Int(exactly: opening.duration / GanttSlotPlan.secondsPerMinute),
              PlanSchedulePart.minutesRange.contains(room),
              try availability.openings(at: now).contains(where: { $0.start <= opening.start && $0.end >= opening.end })
        else { throw Rule.changed }
        let catalog = scope.enabled ? snapshot.catalog : nil
        let index = try OmniTodayIndex.Personal(items: snapshot.items, catalog: catalog, enabled: scope.enabled,
                                                preferences: snapshot.preferences, origin: scope.origin)
        let candidates = try index.schedulingItems(filter: scope.filter)
        let board = try TaskBoardScope(items: snapshot.items, catalog: catalog, version: scope.version,
            enabled: scope.enabled, preferences: snapshot.preferences, dependencies: snapshot.dependencies, now: opening.start)
        let access = GanttMove.Access(catalog: catalog, items: snapshot.items)
        let bounds = try GanttDateBounds.Index(timeBlocks: snapshot.items, catalog: catalog)
        let settings = snapshot.preferences.effectiveCapacity
        var rows = [Candidate]()
        for item in candidates {
            try Task.checkCancellation()
            guard let card = board.cards[item.reviewIdentity], card.item == item, card.allowsNextStep,
                  access.canSchedule(item), !scope.pending || item.origin != .omniFocus,
                  card.schedule?.inherited != true,
                  let step = card.nextStep(now: now, catalog: catalog, settings: settings), !step.active else { continue }
            let request = SmartSlotRequest(item: item, day: opening.start, version: scope.version, after: clock)
            guard let limits = try? SmartSlotPlan.limits(request, range: availability.range,
                                                        bounds: bounds.resolve(item), now: now),
                  limits.start <= opening.start, limits.end > opening.start,
                  let free = Int(exactly: floor(min(opening.end, limits.end).timeIntervalSince(opening.start)
                                                / GanttSlotPlan.secondsPerMinute)) else { continue }
            // Only an explicit drag may replace a single timed reservation.
            // A move reuses its own capacity. The batch preview excludes that
            // exact task, recomputes the full day and refuses any different slot.
            if item.id == moving, item.scheduleParts == nil,
               let old = try MeetingSchedule.interval(for: item, catalog: catalog, settings: settings) {
                let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
                let minutes = max(DayTimelineLayout.minBlockMinutes, estimate ?? settings.defaultBlockMinutes)
                guard old.start >= availability.range.start, old.end <= availability.range.end,
                      !GanttScheduleSpan.isMilestone(item, settings: settings),
                      (item.durationDays ?? SmartSlotPlan.Rule.singleDay) == SmartSlotPlan.Rule.singleDay,
                      minutes <= free else { continue }
                let effort = try PlanRemainder(item: item, now: now, catalog: catalog, settings: settings)
                rows.append(Candidate(item: item, minutes: minutes, unreserved: nil, future: effort.futureMinutes,
                    due: card.deadline, priority: snapshot.preferences.quadrantConfig?.classify(item.tags).quadrant,
                    idleDays: step.idleDays, remainder: effort, originalSlot: old))
                continue
            }
            let available = min(free, availability.allowedMinutes(for: item.id))
            guard available > .zero else { continue }

            // Never move a timed block to fill an opening. An existing split
            // keeps all its parts, including pins and the mirrored first part.
            let unreserved: Int?
            let future: Int
            if let parts = item.scheduleParts {
                guard step.action == .append, let first = parts.first,
                      try first.interval().end <= opening.start,
                      let remaining = step.remainingMinutes, let gap = step.gapMinutes else { continue }
                unreserved = gap
                future = remaining - gap
            } else {
                guard item.plannedClock == nil, card.schedule?.time == nil,
                      (item.planned ?? card.schedule?.day ?? availability.range.start) <= availability.range.start,
                      !GanttScheduleSpan.isMilestone(item, settings: settings),
                      (item.durationDays ?? SmartSlotPlan.Rule.singleDay) == SmartSlotPlan.Rule.singleDay,
                      step.remainingMinutes != nil || step.actualSeconds == .zero else { continue }
                unreserved = step.remainingMinutes
                future = .zero
            }
            let needed = unreserved ?? settings.defaultBlockMinutes
            guard needed > .zero else { continue }
            let minutes: Int
            if item.origin == .omniFocus || unreserved == nil {
                minutes = max(needed, DayTimelineLayout.minBlockMinutes)
                guard minutes <= available else { continue }
            } else {
                minutes = min(needed, available)
            }
            let effort = try PlanRemainder(item: item, now: now, catalog: catalog, settings: settings)
            guard effort.gapMinutes == unreserved, effort.futureMinutes == future else { continue }
            rows.append(Candidate(item: item, minutes: minutes, unreserved: unreserved, future: future,
                due: card.deadline, priority: snapshot.preferences.quadrantConfig?.classify(item.tags).quadrant,
                idleDays: step.idleDays, remainder: effort))
        }
        self.scope = scope
        self.day = availability.range
        self.opening = opening
        self.reference = now
        self.candidates = rows.sorted(by: Candidate.earlier)
    }

    /// Use the ordinary smart scheduler for the preview and again for the
    /// confirmation. A partial pass only reserves this pass, never the whole gap.
    func preview(_ candidate: Candidate, minutes: Int, snapshot: Snapshot, now: Date,
                 archive: GanttLagArchive, previous: SmartBatchPlan? = nil) throws -> SmartBatchPlan {
        guard reference == now, scope.zone == .current, candidates.contains(candidate),
              candidate.duration(String(minutes)) == minutes else { throw Rule.changed }
        let item = candidate.item
        var request = previous?.request ?? SmartBatchRequest(day: day.start, version: scope.version,
                                                             selected: [item.id], endExclusive: day.end)
        guard request.selected == [item.id], request.version == scope.version else { throw Rule.changed }
        if item.scheduleParts != nil {
            // RemainingReservation subtracts future bookings exactly once.
            guard let effort = candidate.remainder else { throw Rule.changed }
            request.remaining[item.id] = try effort.confirmedRemaining(forReservation: minutes)
            request.placement = opening.start
        } else {
            if candidate.canShorten { request.minutes[item.id] = minutes }
            request.exactStart = opening.start
        }
        if let previous, request != previous.request { throw Rule.changed }
        let plan = try SmartBatchPlan(request: request, now: now, feed: snapshot.feed, enabled: snapshot.includeCalendar,
            readable: snapshot.readable, items: snapshot.items, catalog: scope.enabled ? snapshot.catalog : nil,
            preferences: snapshot.preferences, dependencies: snapshot.dependencies, archive: archive,
            includeWeekends: true, constraintCatalog: snapshot.catalog)
        let expected = DateInterval(start: opening.start, duration: TimeInterval(minutes) * GanttSlotPlan.secondsPerMinute)
        guard plan.count == Rule.single, plan.rows.count == Rule.single, let row = plan.rows.first,
              row.item == item, expected.end <= opening.end, row.slots == [expected]
        else { throw plan.rows.first?.reason.map { Problem($0) } ?? Rule.changed }
        return plan
    }
}
