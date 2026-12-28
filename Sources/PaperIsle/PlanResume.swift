import Foundation

/// A read-only shortcut into the existing task. It never copies a saved
/// duration into a new timer, and does not depend on a planned date.
struct PlanResume: Sendable {
    let item: PlanItem
    let endedAt: Date
    let lastSeconds: Int
    let totalSeconds: Int

    /// The store has already checked the archive, including overlaps and span
    /// ordering. Manual entries can be backfilled in any order.
    static func latest(in items: [PlanItem], preferences: PlanPreferences, filter: PlanFilter,
                       catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [],
                       omniEnabled: Bool, now: Date) throws -> Self? {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        guard items.count <= PlanPolicy.maxItems, dependencies.count <= PlanDependencyValidator.maxDependencies,
              Set(items.lazy.map(\.id)).count == items.count else { throw PlanPolicy.invalid }
        guard preferences.group != .tag || preferences.hidden.isDisjoint(with: filter.selected) else {
            throw PlanReport.Format.stale
        }
        guard items.contains(where: { $0.isUnfinished && $0.workLog != nil }) else { return nil }
        let directory = omniEnabled ? catalog : nil
        let visible = omniEnabled ? items : items.filter { $0.origin != .omniFocus }
        let scoped = try DayRoutineModel.inScopeItems(visible, catalog: directory,
                                                      preferences: preferences, filter: filter)
        let index = filter.hideUnavailable
            ? PlanTimeIndex(items: items, catalog: directory, dependencies: dependencies) : nil
        var latest: (item: PlanItem, end: Date, session: PlanWorkSession)?
        for item in scoped.items where item.isUnfinished {
            try Task.checkCancellation()
            guard let log = item.workLog else { continue }
            if let index, !PlanTimeModel.availability(
                for: item, referenceDay: now, catalog: directory, projectStatuses: index.statuses,
                blockedByDependency: index.blocked
            ).isAvailable { continue }
            for session in log.sessions {
                guard let end = session.spans.last?.end, end <= now, end > (latest?.end ?? .distantPast) else {
                    continue
                }
                latest = (item, end, session)
            }
        }
        guard let latest else { return nil }
        try latest.item.validate()
        return Self(item: latest.item, endedAt: latest.end, lastSeconds: latest.session.seconds,
                    totalSeconds: latest.item.actualSeconds)
    }
}
