import Foundation
import IsleCore
import OSLog

/// A choice can only be saved against the directory and work scope that
/// produced it. The editor never commits a stale copy of all preferences.
struct ProjectWeeklyGoalSnapshot: Sendable {
    let rows: [ProjectWeeklyGoals.Row]
    let version: UUID
    fileprivate let zone: TimeZone
    fileprivate let omniEnabled: Bool
}

extension ProjectWeeklyGoals {
    /// Include an empty authorized project so that a goal can precede its first
    /// task. A narrowed review may only show projects in its permitted rows.
    static func directory(catalog: OmniCatalog?, scope: PlanWorkScope.Resolution,
                          matching goals: [String: Int]? = nil) throws -> [PlanFacet] {
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        guard let catalog else { return [] }
        let active = PlanProgressRequest.eligibleProjectIDs(in: catalog)
        return try catalog.projectFacets().filter {
            active.contains($0.id) && scope.allowsProject($0.id) && (goals == nil || goals?[$0.id] != nil)
        }
    }

    /// Resolve against the whole project in the week being scheduled. A
    /// temporary selection never removes work already done on a sibling task.
    static func boosted(items: [PlanItem], selected: Set<UUID>, preferences: PlanPreferences,
                        catalog: OmniCatalog?, focus: Date, now: Date) throws -> Set<String> {
        guard let goals = preferences.weeklyProjectGoals, !selected.dropFirst().isEmpty else {
            return []
        }
        let scope = try preferences.workScope.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        let projects = Set(items.compactMap { item -> String? in
            guard selected.contains(item.id), let id = item.project?.id,
                  goals[id] != nil, scope.allowsProject(id) else { return nil }
            return id
        })
        guard !projects.isEmpty else { return [] }
        let relevant = items.filter { $0.project.map { projects.contains($0.id) } == true }
        let start = PlanFilter(scope: .week, focus: max(now, focus)).interval.start
        let result = try Self(items: relevant, preferences: preferences, catalog: catalog,
                              groups: .init(items: items, catalog: catalog), start: start, now: now)
        return Set(result.rows.lazy.filter(\.boost).map(\.id))
    }
}

extension PlanStore {
    func weeklyGoals(start: Date, omniEnabled: Bool) async throws -> ProjectWeeklyGoalSnapshot {
        try WeekPolicy.validate(start)
        let version = generation, zone = TimeZone.current
        try checkRevision(version)
        let job = Task.detached(priority: .userInitiated) { [items, preferences, catalog] in
            try Task.checkCancellation()
            let source = omniEnabled ? catalog : nil
            let work = try preferences.workScope.resolve(catalog: source)
            let directory = try ProjectWeeklyGoals.directory(catalog: source, scope: work)
            let groups = WeekBaseline.Groups(items: items, catalog: catalog)
            let summary = try ProjectWeeklyGoals(items: items.filter(work.includes), preferences: preferences,
                                                catalog: source, groups: groups, start: start, now: .now,
                                                directory: directory)
            return ProjectWeeklyGoalSnapshot(rows: summary.rows, version: version, zone: zone, omniEnabled: omniEnabled)
        }
        let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        try Task.checkCancellation()
        guard zone == .current else { throw PlanArchivePolicy.stale }
        try checkRevision(version)
        PlanArchivePolicy.log.debug("Weekly goal preview ready, projects=\(result.rows.count)")
        return result
    }

    func setWeeklyGoal(project: String, minutes: Int?, snapshot: ProjectWeeklyGoalSnapshot, omniEnabled: Bool) throws {
        guard TaskLinkPolicy.validID(project) else { throw PlanPolicy.invalid }
        if let minutes, !ProjectWeeklyGoals.minuteRange.contains(minutes) { throw ProjectWeeklyGoals.invalid }
        guard snapshot.zone == .current, snapshot.omniEnabled == omniEnabled,
              snapshot.rows.contains(where: { $0.id == project }) else { throw PlanArchivePolicy.stale }
        try checkRevision(snapshot.version)
        var next = preferences
        var goals = next.weeklyProjectGoals ?? [:]
        goals[project] = minutes
        next.weeklyProjectGoals = goals.isEmpty ? nil : goals
        guard next != preferences else { return }
        try configure(next)
        PlanArchivePolicy.log.info("Weekly project goal committed, projects=\(goals.count)")
    }
}
