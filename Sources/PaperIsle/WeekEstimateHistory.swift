import Foundation
import IsleCore

/// A name can identify a group of similar local tasks, never an execution.
/// Group only previously authorized rows. In particular, intersect the input
/// with the current scope before asking which samples belong to a series.
struct WeekEstimateHistory: Sendable {
    private enum Series: Hashable, Sendable {
        case local(project: String, name: String)
        case markdown(project: String, library: UUID, name: String)
        case external(project: String?, source: String)

        init?(_ item: PlanItem, remoteIDs: Set<String>) {
            switch item.origin {
            case .local:
                guard let project = item.project else { return nil }
                self = .local(project: project.id, name: Organization.key(item.title))
            case .markdown:
                guard let project = item.project, let library = item.key?.library else { return nil }
                self = .markdown(project: project.id, library: library, name: Organization.key(item.title))
            case .omniFocus:
                guard let remote = item.remoteID, remoteIDs.contains(remote) else { return nil }
                self = .external(project: item.project?.id, source: TaskLinkPolicy.occurrenceSource(remote) ?? remote)
            }
        }
    }

    private let items: [PlanItem]
    private var members = [UUID: (offset: Int, series: Series)]()
    private var results = [Series: WeekForecast.Result]()

    init(items: [PlanItem], catalog: OmniCatalog?, before end: Date,
         settings: PlanCapacitySettings = .init(), localParents: Set<UUID> = [],
         history: WeekBaselineArchive.History = .init()) throws {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(end)
        try settings.validate()
        guard items.count <= PlanPolicy.maxItems, localParents.count <= PlanPolicy.maxItems,
              (catalog?.taskIDs.count ?? .zero) <= PlanPolicy.maxRemote,
              (catalog?.parents.count ?? .zero) <= PlanPolicy.maxRemote,
              (catalog?.projects.count ?? .zero) <= OmniCatalog.maxProjects else { throw PlanArchivePolicy.full }
        try PlanWorkLog.validate(items)
        try history.validate()
        self.items = items
        let first = history.firstEntries(through: end)
        let parents = localParents.union(items.compactMap(\.localParentID))
        let remoteParents = Set(catalog?.parents.values.map { $0 } ?? [])
        let remoteIDs = Set(catalog?.taskIDs ?? [])
        let statuses = PlanTimeModel.projectStatusMap(catalog: catalog)
        var groups = [Series: [WeekForecast.Observation]]()
        var ids = Set<UUID>(), executions = Set<UUID>(), external = Set<String>()
        for (offset, item) in items.enumerated() {
            try Task.checkCancellation()
            try item.validate()
            guard ids.insert(item.id).inserted, executions.insert(item.reviewIdentity).inserted else {
                throw PlanArchivePolicy.invalidSync
            }
            if let remote = item.remoteID, !external.insert(remote).inserted { throw PlanArchivePolicy.invalidSync }
            let status = item.project.flatMap { statuses[$0.id] }
            let frozen = first[WeekBaseline.Identity(item)]
            guard !item.missing, item.status.countsAsWork, !parents.contains(item.id),
                  item.remoteID.map(remoteParents.contains) != true,
                  status != .dropped, status != .done || item.status == .done,
                  frozen?.container != true, frozen?.milestone != true,
                  !GanttScheduleSpan.isMilestone(item, settings: settings),
                  let series = Series(item, remoteIDs: remoteIDs) else { continue }
            members[item.reviewIdentity] = (offset, series)
            // Partial logs and old undated totals cannot tell us how long this
            // execution took as of the cutoff. Never add the minutes mirror.
            guard item.status == .done, let completed = item.completed, completed < end,
                  let log = item.workLog, log.undatedSeconds == .zero,
                  log.sessions.allSatisfy({ ($0.spans.last?.end ?? .distantFuture) <= end }) else { continue }
            // A recorded absence of an estimate is evidence too. A later edit
            // must never turn a previously unestimated execution into a sample.
            let recorded = frozen != nil ? frozen?.estimate :
                PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
            guard let estimate = recorded else { continue }
            groups[series, default: []].append(.init(id: item.reviewIdentity, completed: completed,
                                                     estimate: estimate, seconds: log.totalSeconds))
        }
        for (key, samples) in groups {
            try Task.checkCancellation()
            results[key] = try WeekForecast.analyze(samples, before: end)
        }
    }

    func forecast(for item: PlanItem) throws -> WeekForecast.Result? {
        try Task.checkCancellation()
        guard let member = members[item.reviewIdentity], items[member.offset] == item else { return nil }
        return results[member.series]
    }

    static func canOffer(_ item: PlanItem) -> Bool {
        item.origin != .omniFocus && item.project != nil && item.isUnfinished &&
            item.scheduleParts == nil && !item.hasSchedulePin && item.milestone != true
    }

    /// The inspector needs a single group from the current plan (including
    /// tasks completed on other dates). Never infer scope from the draft title.
    static func suggestion(for item: PlanItem, items: [PlanItem], preferences: PlanPreferences,
                           filter: PlanFilter, catalog: OmniCatalog?, dependencies: [PlanDependency],
                           before end: Date, history: WeekBaselineArchive.History = .init()) throws -> WeekForecast.Result? {
        try Task.checkCancellation()
        try item.validate()
        guard canOffer(item), let target = Series(item, remoteIDs: []) else { return nil }
        guard items.count <= PlanPolicy.maxItems, try filter.validatedSelection(preferences: preferences) == filter.selected
        else { throw PlanReport.Format.stale }
        try WorkloadScope.validate(items)
        try PlanWorkLog.validate(items)
        try LocalTaskTree.check(items)
        try catalog?.validate(items: items)
        try PlanDependencyValidator.validate(dependencies, items: items)
        let scoped = try DayRoutineModel.inScopeItems(items, catalog: catalog, preferences: preferences, filter: filter)
        let time = filter.hideUnavailable && filter.scope != .review
            ? PlanTimeIndex(items: items, catalog: catalog, dependencies: dependencies) : nil
        let matches = try scoped.items.filter { candidate in
            try Task.checkCancellation()
            guard candidate.origin == item.origin, candidate.project?.id == item.project?.id,
                  Series(candidate, remoteIDs: []) == target else { return false }
            return DayRoutineModel.visibleForReport(candidate, referenceDay: candidate.planned ?? filter.focus,
                                                    time: time, catalog: catalog)
        }
        let samples = try Self(items: matches, catalog: catalog, before: end, settings: preferences.effectiveCapacity,
                               localParents: Set(items.compactMap(\.localParentID)), history: history)
        return try samples.forecast(for: item)
    }
}
