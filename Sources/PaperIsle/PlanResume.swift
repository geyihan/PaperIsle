import Foundation

/// A read-only shortcut into the existing task. It never copies a saved
/// duration into a new timer, and does not depend on a planned date.
struct PlanResume: Sendable {
    let item: PlanItem
    let endedAt: Date
    let lastSeconds: Int
    let totalSeconds: Int
    let projectLabel: String
    let progress: PlanProgress?

    /// The store has already checked the archive, including overlaps and span
    /// ordering. Manual entries can be backfilled in any order.
    static func latest(in items: [PlanItem], preferences: PlanPreferences, filter: PlanFilter,
                       catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [],
                       omniEnabled: Bool, now: Date) throws -> Self? {
        try byProject(in: items, preferences: preferences, filter: filter, catalog: catalog,
                      dependencies: dependencies, omniEnabled: omniEnabled, now: now).first
    }

    /// Keep the best candidate *after* filtering. A more recent hidden or
    /// temporarily unavailable task cannot mask an eligible task in its project.
    static func byProject(in items: [PlanItem], preferences: PlanPreferences, filter: PlanFilter,
                          catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [],
                          omniEnabled: Bool, now: Date, allowedIDs: Set<UUID>? = nil,
                          pending: Bool = false) throws -> [Self] {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        guard items.count <= PlanPolicy.maxItems, dependencies.count <= PlanDependencyValidator.maxDependencies,
              (allowedIDs?.count ?? .zero) <= PlanPolicy.maxItems,
              Set(items.lazy.map(\.id)).count == items.count else { throw PlanPolicy.invalid }
        try WeekIdentities.validate(items)
        guard preferences.group != .tag || preferences.hidden.isDisjoint(with: filter.selected) else {
            throw PlanReport.Format.stale
        }
        guard items.contains(where: { $0.isUnfinished && ($0.workLog != nil || $0.progressLog != nil) }) else { return [] }
        let directory = omniEnabled ? catalog : nil
        let visible = omniEnabled ? items : items.filter { $0.origin != .omniFocus }
        let scoped = try DayRoutineModel.inScopeItems(visible, catalog: directory,
                                                      preferences: preferences, filter: filter)
        let index = filter.hideUnavailable
            ? PlanTimeIndex(items: items, catalog: directory, dependencies: dependencies) : nil
        let eligibleProjects = PlanProgressRequest.eligibleProjectIDs(in: directory)
        let live = Set(directory?.taskIDs ?? [])
        typealias Candidate = (item: PlanItem, end: Date, seconds: Int, progress: PlanProgress?, order: Int)
        var chosen = [String?: Candidate]()
        for (order, item) in scoped.items.enumerated() where item.isUnfinished {
            try Task.checkCancellation()
            guard item.workLog != nil || item.progressLog != nil,
                  allowedIDs?.contains(item.id) != false,
                  item.origin != .omniFocus || (!pending && item.remoteID.map(live.contains) == true),
                  PlanProgressRequest.eligible(item, omniEnabled: omniEnabled, catalog: directory,
                                               eligibleProjects: eligibleProjects) else { continue }
            if let index, !PlanTimeModel.availability(
                for: item, referenceDay: now, catalog: directory, projectStatuses: index.statuses,
                blockedByDependency: index.blocked
            ).isAvailable { continue }
            let progress = item.progressLog?.entries.last { $0.date <= now && !$0.isMissedReservationNote }
            var end = progress?.date ?? .distantPast
            var seconds = Int.zero
            for session in item.workLog?.sessions ?? [] {
                // A linked note and its work interval share a timestamp.
                guard let date = session.spans.last?.end, date <= now, date >= end else { continue }
                end = date
                seconds = session.seconds
            }
            let project = item.project?.id
            if end > (chosen[project]?.end ?? .distantPast) {
                chosen[project] = (item, end, seconds, progress, order)
            }
        }
        let ordered = try chosen.values.sorted { lhs, rhs in
            try Task.checkCancellation()
            return lhs.end == rhs.end ? lhs.order < rhs.order : lhs.end > rhs.end
        }
        let paths = try WorkloadScope.paths(for: ordered.map { $0.item }, snapshot: visible, catalog: directory)
        return try ordered.map { row in
            try Task.checkCancellation()
            try row.item.validate()
            let label = row.item.project.flatMap { paths[$0.id] } ?? PlanGroup.project.unassigned
            return Self(item: row.item, endedAt: row.end, lastSeconds: row.seconds,
                        totalSeconds: row.item.actualSeconds, projectLabel: label, progress: row.progress)
        }
    }
}
