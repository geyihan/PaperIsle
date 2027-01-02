import SwiftUI
import IslePlanning
import IsleCore
import OSLog

private enum GoalTaskOutcomeUI {
    static let toggleTitle = "完成计入成果"
    static let helpText = "首次完成计入成果，需证据目标转为待验证。关闭或重开不删历史记录。"
    static let unavailableError = "当前任务或目标状态已变化，无法修改计数设置。"
    static let externalPendingError = "外部任务待核对，暂不能修改计数设置。"
    static let unmountedError = "来源文库未挂载，暂不能修改计数设置。"
    static let toggleStage = "outcome-toggle"
    static let syncStage = "outcome-sync"
    static let toggleErrorPrefix = "无法更新计数设置："
    static let syncErrorPrefix = "成果计数同步失败："
    static let controlSpacing: CGFloat = 2
    static let errorPadding: CGFloat = 6

    static func isEligibleGoal(_ goal: GoalItem) -> Bool {
        goal.status == .active && goal.primaryMetric.kind == .count
    }

    static func isMutableCycle(_ cycle: GoalCycle, at now: Date) -> Bool {
        switch cycle.effectiveStatus(at: now) {
        case .draft, .scheduled, .active: true
        default: false
        }
    }

    @MainActor
    static func isExternalPending(_ item: PlanItem, model: Workspace) -> Bool {
        item.origin == .omniFocus && model.omniRefresh.requiresRefresh
    }

    static func isMounted(_ link: GoalTaskLink, goal: GoalItem, mounted: Set<UUID>) -> Bool {
        let linkMounted = link.sourceDocumentKey.map { mounted.contains($0.library) } ?? true
        return linkMounted && goal.materialKeys.allSatisfy { mounted.contains($0.library) }
    }

    static func uniqueItems<Origin: Hashable>(
        from items: [PlanItem],
        key: (PlanItem) -> SourceKey<Origin>
    ) -> [SourceKey<Origin>: PlanItem] {
        var result: [SourceKey<Origin>: PlanItem] = [:]
        var duplicates = Set<SourceKey<Origin>>()
        for item in items {
            let sourceKey = key(item)
            guard !duplicates.contains(sourceKey) else { continue }
            if result.updateValue(item, forKey: sourceKey) != nil {
                result.removeValue(forKey: sourceKey)
                duplicates.insert(sourceKey)
            }
        }
        return result
    }
}

private struct SourceKey<Origin: Hashable>: Hashable {
    let origin: Origin
    let identity: UUID
}

struct GoalTaskOutcomeControl: View {
    let model: Workspace
    let goal: GoalItem
    let cycle: GoalCycle
    let link: GoalTaskLink
    let item: PlanItem
    @UIState private var errorMessage: String?

    init(model: Workspace, goal: GoalItem, cycle: GoalCycle, link: GoalTaskLink, item: PlanItem) {
        self.model = model
        self.goal = goal
        self.cycle = cycle
        self.link = link
        self.item = item
    }

    private var isVisible: Bool {
        GoalTaskOutcomeUI.isEligibleGoal(goal)
            && link.isActive
            && GoalTaskOutcomeUI.isMutableCycle(cycle, at: model.goals.clock())
    }

    var body: some View {
        if isVisible {
            VStack(alignment: .leading, spacing: GoalTaskOutcomeUI.controlSpacing) {
                Toggle(GoalTaskOutcomeUI.toggleTitle, isOn: Binding(
                    get: { link.countsAsOutcome == true },
                    set: { setCountsAsOutcome($0) }
                ))
                .toggleStyle(.checkbox)
                .help(GoalTaskOutcomeUI.helpText)
                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    private func setCountsAsOutcome(_ enabled: Bool) {
        let goalStore = model.goals
        let planStore = model.plans
        let goalRevision = goalStore.generation
        let planRevision = planStore.generation
        guard goalStore.issue == nil, planStore.issue == nil else {
            errorMessage = GoalTaskOutcomeUI.unavailableError
            return
        }
        let origin = GoalStore.sourceOrigin(for: item.origin)
        let visible = GoalTaskAccess.visibleItems(model: model, store: planStore)
        let itemsByKey = GoalTaskOutcomeUI.uniqueItems(from: visible) {
            SourceKey(origin: GoalStore.sourceOrigin(for: $0.origin), identity: $0.reviewIdentity)
        }
        guard let liveItem = itemsByKey[SourceKey(origin: origin, identity: item.reviewIdentity)],
              liveItem == item else {
            errorMessage = GoalTaskOutcomeUI.unavailableError
            return
        }
        guard !GoalTaskOutcomeUI.isExternalPending(liveItem, model: model) else {
            errorMessage = GoalTaskOutcomeUI.externalPendingError
            return
        }
        let mounted = Set(model.shelves.map(\.id))
        guard GoalTaskOutcomeUI.isMounted(link, goal: goal, mounted: mounted) else {
            errorMessage = GoalTaskOutcomeUI.unmountedError
            return
        }
        do {
            try goalStore.mutate(expectedRevision: goalRevision, verifyBeforeCommit: {
                do { try planStore.checkRevision(planRevision) } catch { throw GoalArchivePolicy.stale }
            }) { doc, now in
                guard let currentGoal = doc.goals.first(where: { $0.id == goal.id }),
                      let currentCycle = doc.cycles.first(where: { $0.id == cycle.id }),
                      let idx = doc.links.firstIndex(where: { $0.id == link.id }),
                      currentGoal == goal, currentCycle == cycle, doc.links[idx] == link,
                      GoalTaskOutcomeUI.isEligibleGoal(currentGoal),
                      doc.links[idx].isActive,
                      GoalTaskOutcomeUI.isMutableCycle(currentCycle, at: now),
                      doc.links[idx].goalID == currentGoal.id,
                      doc.links[idx].cycleID == currentCycle.id,
                      doc.links[idx].origin == origin,
                      doc.links[idx].reviewIdentity == liveItem.reviewIdentity,
                      GoalTaskOutcomeUI.isMounted(doc.links[idx], goal: currentGoal, mounted: mounted) else {
                    throw GoalArchivePolicy.stale
                }
                guard doc.links[idx].countsAsOutcome != enabled else { return }
                doc.links[idx].countsAsOutcome = enabled
            }
            errorMessage = nil
        } catch {
            GoalArchivePolicy.log.error("Goal task outcome \(GoalTaskOutcomeUI.toggleStage, privacy: .public) failed")
            errorMessage = GoalTaskOutcomeUI.toggleErrorPrefix + error.localizedDescription
        }
    }
}

struct GoalTaskOutcomeSync: ViewModifier {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    @UIState private var errorMessage: String?

    init(model: Workspace, goalStore: GoalStore, planStore: PlanStore) {
        self._model = ObservedObject(wrappedValue: model)
        self._goalStore = ObservedObject(wrappedValue: goalStore)
        self._planStore = ObservedObject(wrappedValue: planStore)
    }

    private struct SyncKey: Equatable {
        let goalGeneration: UUID
        let planGeneration: UUID
        let mountedLibraries: Set<UUID>
        let omniEnabled: Bool
        let omniPending: Bool
    }

    private var syncKey: SyncKey {
        SyncKey(
            goalGeneration: goalStore.generation,
            planGeneration: planStore.generation,
            mountedLibraries: Set(model.shelves.map(\.id)),
            omniEnabled: model.omniEnabled,
            omniPending: model.omniRefresh.requiresRefresh
        )
    }

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(.red).padding(GoalTaskOutcomeUI.errorPadding)
                }
            }
            .task(id: syncKey) { sync() }
    }

    private func sync() {
        guard !Task.isCancelled, goalStore.issue == nil, planStore.issue == nil else { return }
        let snapshot = goalStore.document
        let activeLinks = snapshot.links.filter { $0.isActive && $0.countsAsOutcome == true }
        guard !activeLinks.isEmpty else {
            errorMessage = nil
            return
        }
        let goalRevision = goalStore.generation
        let planRevision = planStore.generation
        let mounted = Set(model.shelves.map(\.id))
        let visible = GoalTaskAccess.visibleItems(model: model, store: planStore)
        let itemsByKey = GoalTaskOutcomeUI.uniqueItems(from: visible) {
            SourceKey(origin: GoalStore.sourceOrigin(for: $0.origin), identity: $0.reviewIdentity)
        }
        let goalsByID = Dictionary(snapshot.goals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let cyclesByID = Dictionary(snapshot.cycles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = goalStore.clock()
        var nextObservations = snapshot.observations
        let originalCount = nextObservations.count
        do {
            for link in activeLinks {
                guard let goal = goalsByID[link.goalID],
                      GoalTaskOutcomeUI.isMounted(link, goal: goal, mounted: mounted),
                      let item = itemsByKey[SourceKey(origin: link.origin, identity: link.reviewIdentity)],
                      item.status == .done,
                      !GoalTaskOutcomeUI.isExternalPending(item, model: model),
                      let cycle = cyclesByID[link.cycleID] else { continue }
                _ = try GoalTaskOutcomePolicy.append(
                    link: link, item: item, goal: goal, cycle: cycle, now: now, observations: &nextObservations
                )
            }
            guard nextObservations.count > originalCount else {
                errorMessage = nil
                return
            }
            let appended = Array(nextObservations[originalCount...])
            try goalStore.mutate(expectedRevision: goalRevision, verifyBeforeCommit: {
                do { try planStore.checkRevision(planRevision) } catch { throw GoalArchivePolicy.stale }
            }) { doc, _ in
                let existingIDs = Set(doc.observations.map(\.id))
                for observation in appended where !existingIDs.contains(observation.id) {
                    doc.observations.append(observation)
                }
            }
            errorMessage = nil
        } catch {
            GoalArchivePolicy.log.error("Goal task outcome \(GoalTaskOutcomeUI.syncStage, privacy: .public) failed")
            errorMessage = GoalTaskOutcomeUI.syncErrorPrefix + error.localizedDescription
        }
    }
}
