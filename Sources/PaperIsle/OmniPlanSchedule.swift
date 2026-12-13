import Foundation
import OSLog

/// A read-only projection. Neither the local plan nor the concurrency token
/// used to edit an OmniFocus task should ever contain a borrowed date.
struct OmniPlanSchedule: Sendable, Equatable {
    private enum UI {
        static let following = "随上级"
        static let separator = " "
        static let clock = Date.FormatStyle.dateTime.hour().minute().locale(Desktop.dateFormat.locale)
    }

    let day: Date
    let time: Date?
    let inherited: Bool

    /// A local move or time-zone change can separate the stored day from
    /// the exact timestamp. Never attach an old clock time to a new day.
    static func own(day: Date, external: Date?, instant: Date?) -> Self {
        let time = instant.flatMap { value in
            day == external && PlanPolicy.calendar.isDate(day, inSameDayAs: value) ? value : nil
        }
        return Self(day: day, time: time, inherited: false)
    }

    var following: Self { Self(day: day, time: time, inherited: true) }

    private func text(date: String? = nil) -> String {
        [inherited ? UI.following : nil, date, time?.formatted(UI.clock)]
            .compactMap { $0 }.joined(separator: UI.separator)
    }

    var clockLabel: String? { inherited || time != nil ? text() : nil }
    var label: String { text(date: day.formatted(Desktop.dateFormat)) }
    var fullLabel: String { text(date: day.formatted(Desktop.dateFormat.year())) }
}

/// Use the original parent graph, including branches hidden by the current
/// view. A cancelled or explicitly unscheduled parent breaks inheritance.
struct OmniPlanSchedules: Sendable {
    private var resolved = [String: OmniPlanSchedule]()

    init() {}

    /// Callers have validated the catalog against the same complete snapshot.
    /// Only the external editor should ignore local overrides.
    init(validated catalog: OmniCatalog, items: [PlanItem], remoteOnly: Bool = false) throws {
        try Task.checkCancellation()
        var active = Set<String>()
        var pending = [String]()
        for item in items where item.origin == .omniFocus && !item.missing {
            try Task.checkCancellation()
            guard let id = item.remoteID else { throw PlanArchivePolicy.invalidSync }
            let plan = remoteOnly ? item.remotePlan : item.planned
            // A local clear of an existing external plan must stay cleared.
            if item.status.countsAsWork && (plan != nil || item.remotePlan == nil) { active.insert(id) }
            guard let day = plan else {
                if active.contains(id) { pending.append(id) }
                continue
            }
            try PlanPolicy.validateDate(day)
            resolved[id] = .own(day: day, external: item.remotePlan, instant: catalog.plannedDates?[id])
        }

        // Resolve once per snapshot, independently of reader/sibling order.
        var inherited = Int.zero
        for id in pending {
            try Task.checkCancellation()
            var current = id
            var depth = Int.zero
            while let parent = catalog.parents[current], active.contains(parent) {
                depth += 1
                guard depth < PlanPolicy.maxDepth else { throw PlanArchivePolicy.invalidSync }
                if let schedule = resolved[parent] {
                    resolved[id] = schedule.following
                    inherited += 1
                    break
                }
                current = parent
            }
        }
        let total = resolved.count
        PlanArchivePolicy.log.debug("OmniFocus schedules resolved, total=\(total), inherited=\(inherited)")
    }

    subscript(remoteID id: String) -> OmniPlanSchedule? { resolved[id] }

    subscript(_ item: PlanItem) -> OmniPlanSchedule? {
        guard item.origin == .omniFocus, !item.missing, let id = item.remoteID else { return nil }
        return resolved[id]
    }
}
