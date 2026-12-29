import Foundation

/// A display projection. Keep the source task unchanged for sync, undo and stale-write checks.
struct PlanExecution: Equatable, Sendable {
    let status: PlanStatus
    let nextChange: Date?

    init(_ item: PlanItem, at now: Date, catalog: OmniCatalog?, settings: PlanCapacitySettings) {
        guard item.status == .todo, !item.missing, (try? PlanPolicy.validateDate(now)) != nil else {
            status = item.status
            nextChange = nil
            return
        }
        if item.actualSeconds > .zero {
            status = .doing
            nextChange = nil
            return
        }
        let range = Self.nextInterval(for: item, after: now, catalog: catalog, settings: settings)
        if let range, range.start <= now {
            status = .doing
            nextChange = range.end
        } else {
            status = .todo
            nextChange = range?.start
        }
    }

    /// The interval is half-open. A gap between two segments is not time spent on a task.
    private static func nextInterval(for item: PlanItem, after now: Date, catalog: OmniCatalog?,
                                     settings: PlanCapacitySettings) -> DateInterval? {
        if let parts = item.scheduleParts {
            guard parts.count <= PlanSchedulePart.maximumCount,
                  parts.first?.uses(PlanPolicy.calendar.timeZone) == true else { return nil }
            for part in parts {
                if let interval = try? part.interval(), interval.end > now { return interval }
            }
            return nil
        }
        guard let day = item.planned, (try? PlanPolicy.validateDate(day)) != nil,
              let range = try? MeetingSchedule.interval(for: item, catalog: catalog, settings: settings),
              now < range.end else { return nil }
        // The timeline draws a remote clock in minutes, but its start may contain seconds.
        if item.plannedClock == nil, item.origin == .omniFocus, let id = item.remoteID,
           let start = catalog?.plannedDates?[id], start >= range.start, start < range.end {
            return DateInterval(start: start, end: range.end)
        }
        return range
    }
}
