import IsleCore
import IslePlanning
import OSLog
import SwiftUI

private enum Copy {
    static let button = "改绑 OmniFocus"
    static let title = "改绑到已有 OmniFocus 任务"
    static let notice = "原本地任务将保留，不会移动任何记录、耗时或进度，也不会修改 OmniFocus。"
    static let picker = "目标任务"
    static let placeholder = "请选择任务"
    static let empty = "暂无可绑定的已同步 OmniFocus 待办任务。"
    static let cancel = "取消"
    static let confirm = "确认改绑"
    static let failed = "改绑失败，请刷新后重试。"
    static let omniDisabled = "OmniFocus 集成未启用。"
    static let pendingReceipt = "存在待处理回执，暂时无法改绑。"
    static let selectRequired = "请选择要改绑的 OmniFocus 任务。"
    static let sourceUnmounted = "来源文档所在书库未挂载，无法改绑。"
    static let hasChildren = "原本地任务包含子任务，无法改绑。"
    static let missingTask = "任务已缺失，无法改绑。"
    static let invalidTask = "仅支持将本地待办任务改绑至其他 OmniFocus 待办任务。"
    static let cycleLocked = "当前周期状态不允许改绑。"
    static let localHierarchy = "重复任务或子任务无法改绑。"
    static let hasData = "原本地任务已有工时、进度或分段记录，无法改绑。"
    static let countsAsOutcome = "已计入成果的关联无法改绑。"
    static let hasReference = "相关任务已存在其他有效关联或引用，无法改绑。"
}

struct GoalOmniBindingButton: View {
    let model: Workspace
    let goal: GoalItem
    let cycle: GoalCycle
    let link: GoalTaskLink
    let item: PlanItem

    @UIState private var isPresented = false
    @UIState private var candidates: [PlanItem] = []
    @UIState private var selectedID: UUID?
    @UIState private var error: String?
    @UIState private var goalVersion: UUID?
    @UIState private var planVersion: UUID?

    init(model: Workspace, goal: GoalItem, cycle: GoalCycle, link: GoalTaskLink, item: PlanItem) {
        self.model = model
        self.goal = goal
        self.cycle = cycle
        self.link = link
        self.item = item
    }

    var body: some View {
        if model.omniEnabled, item.origin == .local, link.isPrimaryGoal {
            Button(Copy.button) { open() }
                .popover(isPresented: $isPresented) {
                    let versionMatches = goalVersion == model.goals.generation &&
                        planVersion == model.plans.generation
                    VStack(alignment: .leading, spacing: MistLayout.gap) {
                        Text(Copy.title).font(.headline)
                        Text(Copy.notice).font(.caption).foregroundStyle(.secondary)
                        if !versionMatches || candidates.isEmpty {
                            Text(Copy.empty).font(.caption).foregroundStyle(.secondary)
                        } else {
                            Picker(Copy.picker, selection: $selectedID) {
                                Text(Copy.placeholder).tag(UUID?.none)
                                ForEach(candidates) { candidate in
                                    Text(GoalOmniBinding.label(for: candidate)).tag(UUID?.some(candidate.id))
                                }
                            }
                        }
                        if let error {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                        HStack {
                            Spacer()
                            Button(Copy.cancel) { isPresented = false }
                            Button(Copy.confirm) { confirm() }
                                .disabled(!versionMatches || selectedID == nil || candidates.isEmpty)
                        }
                    }
                    .padding()
                    .frame(width: Desktop.sheetWidth)
                }
                .onChange(of: model.plans.generation) { invalidate() }
                .onChange(of: model.goals.generation) { invalidate() }
                .onChange(of: model.shelves.map(\.id)) { invalidate() }
                .onChange(of: isPresented) {
                    if !isPresented { clearCache() }
                }
        }
    }

    private func invalidate() {
        guard isPresented else { return }
        isPresented = false
        clearCache()
    }

    private func clearCache() {
        candidates = []
        selectedID = nil
        goalVersion = nil
        planVersion = nil
        error = nil
    }

    private func open() {
        goalVersion = model.goals.generation
        planVersion = model.plans.generation
        selectedID = nil
        error = model.goals.pendingReceipt == nil ? nil : Copy.pendingReceipt
        let plans = model.plans
        let visible = GoalTaskAccess.visibleItems(model: model, store: plans)
        candidates = GoalOmniBinding.eligible(in: visible, model: model, plans: plans)
        isPresented = true
    }

    private func confirm() {
        do {
            guard let goalVersion, let planVersion else { throw GoalArchivePolicy.stale }
            let plans = model.plans
            let goals = model.goals
            guard model.omniEnabled else { throw Problem(Copy.omniDisabled) }
            guard goals.pendingReceipt == nil else { throw Problem(Copy.pendingReceipt) }
            guard link.goalID == goal.id, link.cycleID == cycle.id, goal.cycleID == cycle.id else {
                throw GoalArchivePolicy.stale
            }
            guard let selectedID, let target = candidates.first(where: { $0.id == selectedID }) else {
                throw Problem(Copy.selectRequired)
            }
            if let library = link.sourceDocumentKey?.library,
               !Set(model.shelves.map(\.id)).contains(library) {
                throw Problem(Copy.sourceUnmounted)
            }
            let visible = GoalTaskAccess.visibleItems(model: model, store: plans)
            guard visible.contains(item),
                  GoalOmniBinding.eligible(in: visible, model: model, plans: plans).contains(target) else {
                throw GoalArchivePolicy.stale
            }
            guard !plans.items.contains(where: { $0.localParentID == item.id }) else {
                throw Problem(Copy.hasChildren)
            }
            try goals.mutate(
                expectedRevision: goalVersion,
                verifyBeforeCommit: { try plans.checkRevision(planVersion) }
            ) { doc, now in
                try GoalOmniBinding.swap(oldLink: link, source: item, target: target, in: &doc, at: now)
            }
            GoalArchivePolicy.log.info("goal-omni-bind success goal=\(goal.id.uuidString, privacy: .private) from=\(item.id.uuidString, privacy: .private) to=\(target.id.uuidString, privacy: .private)")
            isPresented = false
        } catch {
            self.error = error.localizedDescription.isEmpty ? Copy.failed : error.localizedDescription
            GoalArchivePolicy.log.error("goal-omni-bind failed type=\(String(describing: type(of: error)), privacy: .public)")
        }
    }
}

@MainActor
enum GoalOmniBinding {
    static func label(for item: PlanItem) -> String {
        guard let project = item.project?.fullName, !project.isEmpty else { return item.title }
        return "\(item.title) · \(project)"
    }

    static func eligible(in visible: [PlanItem], model: Workspace, plans: PlanStore) -> [PlanItem] {
        guard model.omniEnabled else { return [] }
        let access = OmniCompletionAccess(
            enabled: model.omniEnabled,
            catalog: plans.catalog,
            pending: model.omniWrites.pendingCompletion,
            requiresRefresh: model.omniRefresh.requiresRefresh,
            items: plans.items
        )
        return visible.filter { item in
            guard item.origin == .omniFocus, item.status == .todo,
                  access.allows(item), access.marker(item) == nil,
                  let remoteID = item.remoteID, !remoteID.isEmpty else { return false }
            return !access.belongsToSeries(remoteID)
        }
    }

    @discardableResult
    static func swap(
        oldLink: GoalTaskLink,
        source: PlanItem,
        target: PlanItem,
        in doc: inout GoalArchiveDocument,
        at now: Date
    ) throws -> GoalTaskLink {
        try source.validate()
        try target.validate()
        guard !source.missing, !target.missing else { throw Problem(Copy.missingTask) }
        guard source.origin == .local, source.status == .todo,
              target.origin == .omniFocus, target.status == .todo,
              source.id != target.id else { throw Problem(Copy.invalidTask) }
        guard let index = doc.links.firstIndex(where: { $0.id == oldLink.id }) else {
            throw GoalArchivePolicy.stale
        }
        let current = doc.links[index]
        guard current == oldLink, current.isActive, current.isPrimaryGoal,
              current.origin == .local, current.taskID == source.id,
              current.reviewIdentity == source.reviewIdentity,
              current.linkedAt <= now else { throw GoalArchivePolicy.stale }
        guard let cycle = doc.cycles.first(where: { $0.id == current.cycleID }) else {
            throw GoalArchivePolicy.stale
        }
        switch cycle.effectiveStatus(at: now) {
        case .draft, .scheduled, .active: break
        default: throw Problem(Copy.cycleLocked)
        }
        guard source.localRepeat == nil, source.localParentID == nil else { throw Problem(Copy.localHierarchy) }
        guard !source.hasSessionFields, source.actualMinutes == nil, source.progressLog == nil else {
            throw Problem(Copy.hasData)
        }
        guard current.countsAsOutcome != true else { throw Problem(Copy.countsAsOutcome) }
        let ids: Set<UUID> = [source.id, target.id]
        let reviewIDs: Set<UUID> = [source.reviewIdentity, target.reviewIdentity]
        let matchesTask: (UUID?) -> Bool = { $0.map(ids.contains) ?? false }
        let hasOtherLink = doc.links.contains {
            $0.id != current.id && $0.cycleID == current.cycleID && $0.isActive &&
                (ids.contains($0.taskID) || reviewIDs.contains($0.reviewIdentity))
        }
        let hasReference = doc.commitments.contains { matchesTask($0.taskID) } ||
            doc.observations.contains { matchesTask($0.linkedTaskID) } ||
            doc.goals.contains { $0.milestones.contains { matchesTask($0.linkedTaskID) } }
        guard !hasOtherLink, !hasReference else { throw Problem(Copy.hasReference) }
        var next = doc
        next.links[index].unlinkedAt = now
        let created = try GoalStore.applyTaskLink(
            target,
            toGoal: current.goalID,
            isPrimary: true,
            candidateWeekIndex: current.candidateWeekIndex,
            milestoneID: current.milestoneID,
            sourceDocumentKey: current.sourceDocumentKey?.entryKey,
            sourceLine: current.sourceLine,
            isKeyAction: current.isKeyAction,
            in: &next,
            at: now
        )
        doc = next
        return created
    }
}
