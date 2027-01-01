import SwiftUI
import IsleCore
import IslePlanning

/// Weekly metrics and report exports must authorize the same underlying evidence.
/// Only the full plan inventory can distinguish deletion from scope filtering.
struct GoalEvidenceAccess {
    private var visibleIDs = Set<UUID>()
    private var visibleRemoteIDs = Set<String>()
    private var retainedIDs = Set<UUID>()
    private let mounted: Set<UUID>

    init(tasks: [GoalTaskSnapshot], mounted: Set<UUID>, omniEnabled: Bool, goals: [GoalItem],
         observations: [GoalObservation], commitments: [GoalWeekCommitment], links: [GoalTaskLink]) {
        self.mounted = mounted
        for task in tasks {
            retainedIDs.insert(task.id)
            retainedIDs.insert(task.reviewIdentity)
            guard task.isVisibleInCurrentScope, !task.isRestrictedByScope, !task.isMissing,
                  task.origin != .omniFocus || omniEnabled else { continue }
            visibleIDs.insert(task.id)
            if task.origin == .omniFocus, let id = task.remoteID { visibleRemoteIDs.insert(id) }
        }
        for commitment in commitments {
            retainedIDs.insert(commitment.taskID)
            retainedIDs.insert(commitment.reviewIdentity)
        }
        for goal in goals {
            retainedIDs.formUnion(goal.milestones.compactMap(\.linkedTaskID))
        }
        retainedIDs.formUnion(observations.compactMap(\.linkedTaskID))
        for link in links where link.isActive || link.origin != .local || link.remoteID != nil ||
                link.sourceDocumentKey != nil || link.sourceLine != nil || link.milestoneID != nil {
            retainedIDs.insert(link.taskID)
            retainedIDs.insert(link.reviewIdentity)
        }
    }

    private func allows(_ document: GoalDocumentRef?, _ taskID: UUID?) -> Bool {
        (document.map { mounted.contains($0.library) } ?? true) && (taskID.map(visibleIDs.contains) ?? true)
    }

    func allows(_ node: GoalMilestone) -> Bool {
        allows(node.evidenceDocumentKey, node.linkedTaskID)
    }

    func allows(_ observation: GoalObservation) -> Bool {
        guard allows(observation.evidenceDocumentKey, observation.linkedTaskID) else { return false }
        return observation.sourceOrigin != .omniFocus ||
            observation.remoteSourceID.map(visibleRemoteIDs.contains) == true
    }

    func isRemovedLocalHistory(_ link: GoalTaskLink, now: Date) -> Bool {
        guard let end = link.unlinkedAt, link.linkedAt <= end, end <= now else { return false }
        return link.origin == .local && link.taskID == link.reviewIdentity && !retainedIDs.contains(link.taskID)
    }
}

/// All weekly surfaces use the same access check, including the small score in
/// the ordinary weekly reflection. Never fall back to the stored fraction.
struct GoalWeekReadout: Sendable {
    struct Key: Equatable, Sendable {
        let cycleID: UUID
        let week: GoalWeekWindow
        let goals, plans: UUID
        let mounted: Set<UUID>
        let external: Bool
        let zone: TimeZone
        let unavailable: Bool
        private let began: Bool
        private let ended: Bool

        @MainActor
        init(model: Workspace, store: PlanStore, goalStore: GoalStore, cycle: GoalCycle, week: GoalWeekWindow) {
            self.cycleID = cycle.id
            self.week = week
            self.goals = goalStore.generation
            self.plans = store.generation
            self.mounted = Set(model.shelves.map(\.id))
            self.external = model.omniEnabled
            self.zone = .current
            self.unavailable = store.issue != nil || goalStore.issue != nil
            let now = goalStore.clock()
            self.began = now >= week.start
            self.ended = now >= min(week.endExclusive, cycle.endedEarlyAt ?? week.endExclusive)
        }

        @MainActor
        func validate(model: Workspace, store: PlanStore, goalStore: GoalStore, cycle: GoalCycle) throws {
            guard !unavailable, self == Self(model: model, store: store, goalStore: goalStore, cycle: cycle, week: week),
                  goalStore.cycles.contains(cycle) else { throw GoalCyclePolicy.archiveStale }
            try store.checkRevision(plans)
        }
    }

    private struct Instance: Hashable, Sendable {
        let source: GoalSourceOrigin
        let review: UUID
    }

    let key: Key
    let snapshots: [GoalTaskSnapshot]
    let summary: GoalWeekExecutionSummary
    let evaluations: [UUID: GoalEvaluation]
    let minutesByGoal: [UUID: Int]
    let totalMinutes: Int
    let unlogged: Int
    let visibleTasks: [UUID: PlanItem]
    private let instances: [Instance: UUID]

    func task(for commitment: GoalWeekCommitment) -> PlanItem? {
        let occurrence = Instance(source: commitment.origin, review: commitment.reviewIdentity)
        return instances[occurrence].flatMap { visibleTasks[$0] }
    }

    init(key: Key, cycle: GoalCycle, document: GoalArchiveDocument, items: [PlanItem],
         preferences: PlanPreferences, catalog: OmniCatalog?, now: Date, detailed: Bool) throws {
        let denied = Problem(GoalCyclePolicy.restrictedSummaryNotice)
        guard !key.unavailable, key.cycleID == cycle.id, document.cycles.contains(cycle),
              try !preferences.workScope.resolve(catalog: key.external ? catalog : nil).unavailable else { throw denied }
        let week = key.week
        let rows = try GoalStore.taskSnapshots(
            from: items, preferences: preferences, catalog: catalog, omniEnabled: key.external,
            mountedLibraryIDs: key.mounted, weekWindow: week, now: now
        )
        try Task.checkCancellation()
        var occurrences = [Instance: UUID]()
        var visible = [UUID: PlanItem]()
        var allowed = Set<Instance>()
        var unlogged = 0
        let stop = min(week.endExclusive, cycle.endedEarlyAt ?? week.endExclusive)
        let start = max(week.start, cycle.activatedAt ?? week.start)
        for (row, item) in zip(rows, items) where row.isVisibleInCurrentScope && !row.isRestrictedByScope {
            let instance = Instance(source: row.origin, review: row.reviewIdentity)
            guard allowed.insert(instance).inserted else { throw denied }
            guard !row.isMissing else { continue }
            occurrences[instance] = item.id
            visible[item.id] = item
            if row.isCompleted, row.actualSecondsInWeek == .zero, let time = row.completedAt,
               time >= start, time < stop, time <= now { unlogged += 1 }
        }
        func mounted(_ reference: GoalDocumentRef?) -> Bool {
            reference.map { key.mounted.contains($0.library) } ?? true
        }
        let goals = document.goals.filter { $0.cycleID == cycle.id }
        let links = document.links.filter { $0.cycleID == cycle.id }
        let observations = document.observations.filter { $0.cycleID == cycle.id }
        let cycleCommitments = document.commitments.filter { $0.cycleID == cycle.id }
        let commitments = cycleCommitments.filter { $0.weekIndex == week.index }
        let evidence = GoalEvidenceAccess(tasks: rows, mounted: key.mounted, omniEnabled: key.external,
                                          goals: goals, observations: observations,
                                          commitments: cycleCommitments, links: links)
        // A missing or restricted evidence source must not be recoverable through
        // an old settlement, a metric percentage, an hours total, or a prompt.
        for link in links where link.linkedAt < stop && (link.unlinkedAt.map { $0 > start } ?? true) {
            if evidence.isRemovedLocalHistory(link, now: now) { continue }
            guard mounted(link.sourceDocumentKey),
                  allowed.contains(Instance(source: link.origin, review: link.reviewIdentity)) else { throw denied }
        }
        for goal in goals {
            guard goal.materialKeys.allSatisfy({ mounted($0) }) else { throw denied }
            guard goal.milestones.allSatisfy({ evidence.allows($0) }) else { throw denied }
        }
        for observation in observations where observation.effectiveAt < stop {
            guard evidence.allows(observation) else { throw denied }
        }
        for commitment in commitments {
            guard (commitment.origin != .omniFocus || key.external),
                  commitment.stageDeliveries.allSatisfy({
                      mounted($0.documentKey) && ($0.sourceOrigin != .omniFocus || key.external)
                  }) else { throw denied }
        }
        try Task.checkCancellation()
        let settlement = document.settlements.first { $0.cycleID == cycle.id && $0.weekIndex == week.index }
        let result = try GoalSettlementEngine.evaluateWeek(cycle: cycle, weekIndex: week.index,
            commitments: commitments, settlement: settlement, tasks: rows, now: now)
        guard !result.hasRestrictedItems, !result.extraAdditionCommitments.contains(where: { $0.verdict == .restricted }) else {
            throw denied
        }
        var evaluations = [UUID: GoalEvaluation]()
        if detailed {
            let byGoal = Dictionary(grouping: observations, by: \.goalID)
            for goal in goals {
                try Task.checkCancellation()
                evaluations[goal.id] = try GoalMetricEngine.evaluate(goal: goal,
                    observations: byGoal[goal.id] ?? [], cycle: cycle, currentWeekIndex: week.index, now: now)
            }
            let effort = try GoalSettlementEngine.weeklyEffort(cycle: cycle, week: week, tasks: rows, links: links, now: now)
            self.totalMinutes = effort.totalMinutes
            self.minutesByGoal = effort.minutesByGoal
        } else {
            self.totalMinutes = .zero
            self.minutesByGoal = [:]
        }
        self.key = key
        self.snapshots = rows
        self.summary = result
        self.visibleTasks = visible
        self.instances = occurrences
        self.evaluations = evaluations
        self.unlogged = unlogged
    }
}

struct GoalWeekReader<Content: View>: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var goalStore: GoalStore
    let cycle: GoalCycle
    let week: GoalWeekWindow
    var detailed = false
    @ViewBuilder let content: (GoalWeekReadout) -> Content
    @UIState private var result: GoalWeekReadout?
    @UIState private var failed: GoalWeekReadout.Key?

    private var key: GoalWeekReadout.Key {
        .init(model: model, store: store, goalStore: goalStore, cycle: cycle, week: week)
    }

    var body: some View {
        let request = key
        VStack(alignment: .leading, spacing: .zero) {
            if request.unavailable || failed == request {
                Label(GoalCyclePolicy.restrictedSummaryNotice, systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
            } else if let result, result.key == request {
                content(result)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: request) { await load(request) }
    }

    private func load(_ request: GoalWeekReadout.Key) async {
        guard request == key, !request.unavailable else { return }
        failed = nil
        let now = goalStore.clock()
        let worker = Task.detached(priority: .userInitiated) {
            [cycle, document = goalStore.document, items = store.items,
             preferences = store.preferences, catalog = store.catalog, detailed] in
            try Task.checkCancellation()
            return try GoalWeekReadout(key: request, cycle: cycle, document: document,
                items: items, preferences: preferences, catalog: catalog, now: now, detailed: detailed)
        }
        do {
            let next = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                             onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == key else { return }
            result = next
        } catch {
            guard !Task.isCancelled, request == key else { return }
            result = nil
            failed = request
        }
    }
}
