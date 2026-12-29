import Foundation

/// A display projection. Keep the source task unchanged for sync, undo and stale-write checks.
struct PlanExecution: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case unscheduled, upcoming, current, missed, doing, done, cancelled

        var label: String {
            switch self {
            case .upcoming: "待开始"
            case .current: "当前时段"
            case .missed: "已错过"
            case .unscheduled: PlanStatus.todo.label
            case .doing: PlanStatus.doing.label
            case .done: PlanStatus.done.label
            case .cancelled: PlanStatus.cancelled.label
            }
        }
    }

    let phase: Phase
    let nextChange: Date?

    /// All timed labels without execution evidence remain in the waiting count.
    var status: PlanStatus {
        switch phase {
        case .doing: .doing
        case .done: .done
        case .cancelled: .cancelled
        case .unscheduled, .upcoming, .current, .missed: .todo
        }
    }

    init(_ item: PlanItem, at now: Date, catalog: OmniCatalog?, settings: PlanCapacitySettings) {
        guard item.status == .todo, !item.missing, (try? PlanPolicy.validateDate(now)) != nil else {
            phase = switch item.status {
            case .todo: .unscheduled
            case .doing: .doing
            case .done: .done
            case .cancelled: .cancelled
            }
            nextChange = nil
            return
        }
        let evidence = Self.firstEvidence(in: item)
        if let evidence, evidence <= now {
            phase = .doing
            nextChange = nil
            return
        }
        let slot = Self.reservation(for: item, at: now, catalog: catalog, settings: settings)
        phase = slot.phase
        nextChange = [slot.boundary, evidence].compactMap { $0 }.min()
    }

    /// A current interval has priority. Between segments we keep an earlier
    /// missed reservation visible until the user explicitly reviews it.
    private static func reservation(for item: PlanItem, at now: Date, catalog: OmniCatalog?,
                                    settings: PlanCapacitySettings) -> (phase: Phase, boundary: Date?) {
        if let parts = item.scheduleParts {
            guard !parts.isEmpty, parts.count <= PlanSchedulePart.maximumCount else { return (.unscheduled, nil) }
            var previousEnd: Date?
            var firstOpen: DateInterval?
            var hasEnded = false
            for part in parts {
                guard part.uses(PlanPolicy.calendar.timeZone), let interval = try? part.interval(),
                      interval.start >= (previousEnd ?? .distantPast) else { return (.unscheduled, nil) }
                if interval.end <= now { hasEnded = true }
                else if firstOpen == nil { firstOpen = interval }
                previousEnd = interval.end
            }
            guard let firstOpen else { return (.missed, nil) }
            if firstOpen.start <= now { return (.current, firstOpen.end) }
            return (hasEnded ? .missed : .upcoming, firstOpen.start)
        }
        guard let day = item.planned, (try? PlanPolicy.validateDate(day)) != nil,
              let range = try? MeetingSchedule.interval(for: item, catalog: catalog, settings: settings)
        else { return (.unscheduled, nil) }
        if now >= range.end { return (.missed, nil) }
        // The timeline draws a remote clock in minutes, but its start may contain seconds.
        var start = range.start
        if item.plannedClock == nil, item.origin == .omniFocus, let id = item.remoteID,
           let precise = catalog?.plannedDates?[id], precise >= range.start, precise < range.end {
            start = precise
        }
        return now < start ? (.upcoming, start) : (.current, range.end)
    }
}
