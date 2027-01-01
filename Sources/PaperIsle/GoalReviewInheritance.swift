import Foundation
import SwiftUI
import IsleCore
import IslePlanning

enum GoalInheritanceTaskEligibility: Equatable, Sendable {
    case eligible
    case alreadyCompleted
    case missing
    case restricted

    var label: String {
        switch self {
        case .eligible: "可按原标识带入下期"
        case .alreadyCompleted: "已完成，不带入"
        case .missing: "原实例已失联或取消，不带入"
        case .restricted: "当前不可见，不带入"
        }
    }
}

struct GoalInheritanceTaskRow: Identifiable, Equatable, Sendable {
    var id: UUID { taskID }
    let taskID: UUID
    let sourceGoalID: UUID
    let title: String
    let eligibility: GoalInheritanceTaskEligibility
}

struct GoalInheritanceResult: Equatable, Sendable {
    let newCycle: GoalCycle
    let createdGoals: [GoalItem]
    let carriedLinks: [GoalTaskLink]
    let skippedRows: [GoalInheritanceTaskRow]
}

enum GoalCycleInheritanceEngine {
    private struct Candidate {
        let row: GoalInheritanceTaskRow
        let item: PlanItem?
        let links: [GoalTaskLink]
    }

    /// The source ID may survive a recurring task's rollover. Bind only the verified
    /// occurrence. Filter goals *before* collapsing shared actions into a single row.
    private static func candidates(
        sourceCycleID: UUID, links: [GoalTaskLink], items: [PlanItem],
        snapshots: [GoalTaskSnapshot], selectedGoalIDs: Set<UUID>?, mountedLibraryIDs: Set<UUID>?
    ) -> [Candidate] {
        let byTask = Dictionary(grouping: items, by: \.id)
        let bySnapshot = Dictionary(grouping: snapshots, by: \.id)
        let selected = links.filter {
            $0.cycleID == sourceCycleID && $0.isActive && (selectedGoalIDs?.contains($0.goalID) ?? true)
        }
        let grouped = Dictionary(grouping: selected, by: \.taskID)
        var seen = Set<UUID>()
        var result = [Candidate]()
        for first in selected where seen.insert(first.taskID).inserted {
            let id = first.taskID
            func skip(_ reason: GoalInheritanceTaskEligibility) -> Candidate {
                let row = GoalInheritanceTaskRow(
                    taskID: id, sourceGoalID: first.goalID,
                    title: reason == .restricted ? "权限受限任务" : "原执行实例不可用", eligibility: reason
                )
                return Candidate(row: row, item: nil, links: [])
            }
            guard let records = byTask[id], records.count == 1, let item = records.first,
                  let projections = bySnapshot[id], projections.count == 1, let snap = projections.first,
                  snap.origin == GoalStore.sourceOrigin(for: item.origin),
                  snap.reviewIdentity == item.reviewIdentity, snap.remoteID == item.remoteID else {
                result.append(skip(.missing))
                continue
            }
            guard snap.isVisibleInCurrentScope, !snap.isRestrictedByScope,
                  item.key.map({ mountedLibraryIDs?.contains($0.library) ?? true }) ?? true else {
                result.append(skip(.restricted))
                continue
            }
            let matching = (grouped[id] ?? []).filter {
                $0.origin == snap.origin && $0.reviewIdentity == snap.reviewIdentity && $0.remoteID == snap.remoteID
            }
            guard !matching.isEmpty, !item.missing, !snap.isMissing, !snap.isCancelled,
                  item.status != .cancelled, !snap.repeatSkipped, item.localRepeat?.skipped != true else {
                result.append(skip(.missing))
                continue
            }
            let visible = matching.filter { link in
                guard let library = link.sourceDocumentKey?.library else { return true }
                return mountedLibraryIDs?.contains(library) ?? true
            }
            guard let owner = visible.first(where: \.isPrimaryGoal) ?? visible.first else {
                result.append(skip(.restricted))
                continue
            }
            let row = GoalInheritanceTaskRow(
                taskID: id, sourceGoalID: owner.goalID, title: item.title,
                eligibility: snap.isCompleted || item.status == .done ? .alreadyCompleted : .eligible
            )
            // Apply the selected owner first. Otherwise an implicit first owner would
            // immediately be closed and create a spurious interval in the new cycle.
            let ordered = [owner] + visible.filter { $0.goalID != owner.goalID }
            result.append(Candidate(row: row, item: item, links: ordered))
        }
        return result
    }

    static func inspectCarryoverTasks(
        sourceCycleID: UUID, links: [GoalTaskLink], items: [PlanItem], snapshots: [GoalTaskSnapshot],
        selectedGoalIDs: Set<UUID>? = nil, mountedLibraryIDs: Set<UUID>? = nil
    ) -> [GoalInheritanceTaskRow] {
        candidates(
            sourceCycleID: sourceCycleID, links: links, items: items, snapshots: snapshots,
            selectedGoalIDs: selectedGoalIDs, mountedLibraryIDs: mountedLibraryIDs
        ).map(\.row)
    }

    private static func freshMetric(_ old: GoalMetric) -> GoalMetric {
        GoalMetric(
            name: old.name, kind: old.kind, unit: old.unit, required: old.required,
            startValue: old.startValue, targetValue: old.targetValue,
            targetCount: old.targetCount, weeklyTargetCount: old.weeklyTargetCount,
            requiresEvidence: old.requiresEvidence, collectionMethod: old.collectionMethod, checkWeeks: old.checkWeeks
        )
    }

    /// Build and validate the cycle, reset goals and associations in one document.
    /// No plan task, original archive record, or previous work log is modified.
    @MainActor
    static func createInheritedDraft(
        from sourceCycleID: UUID,
        newTitle: String,
        newStartDate: Date,
        timeZone: TimeZone = .current,
        selectedGoalIDs: Set<UUID>,
        includeMilestones: Bool,
        includeStrategies: Bool,
        selectedTaskIDs: Set<UUID>,
        items: [PlanItem],
        snapshots: [GoalTaskSnapshot],
        mountedLibraryIDs: Set<UUID>? = nil,
        expectedRevision: UUID? = nil,
        in goalStore: GoalStore
    ) throws -> GoalInheritanceResult {
        let generation = expectedRevision ?? goalStore.generation
        guard generation == goalStore.generation,
              let source = goalStore.cycles.first(where: { $0.id == sourceCycleID }) else {
            throw GoalArchivePolicy.stale
        }
        let now = goalStore.clock()
        let status = source.effectiveStatus(at: now)
        guard status == .archived || status == .pendingReview else {
            throw GoalCyclePolicy.ValidationError(field: "来源周期", message: "仅已归档或待复盘周期可继承。")
        }
        guard !selectedGoalIDs.isEmpty, selectedGoalIDs.count <= GoalCyclePolicy.maxGoalsPerCycle,
              selectedTaskIDs.count <= GoalCyclePolicy.maxLinksPerCycle,
              items.count <= PlanPolicy.maxItems, snapshots.count <= PlanPolicy.maxItems else {
            throw GoalCyclePolicy.ValidationError(field: "继承范围", message: "请选择目标并核对目标与任务数量。")
        }
        let selected = goalStore.goals(in: source.id).filter { selectedGoalIDs.contains($0.id) }
        guard selected.count == selectedGoalIDs.count else { throw GoalArchivePolicy.stale }
        let rows = candidates(
            sourceCycleID: source.id, links: goalStore.links, items: items, snapshots: snapshots,
            selectedGoalIDs: selectedGoalIDs, mountedLibraryIDs: mountedLibraryIDs
        ).filter { selectedTaskIDs.contains($0.row.taskID) }
        guard rows.count == selectedTaskIDs.count else { throw GoalArchivePolicy.stale }
        try GoalCyclePolicy.validateDate(newStartDate, field: "起始周日期")
        let title = try GoalCyclePolicy.validateSingleLine(newTitle, field: "周期名称", limit: GoalCyclePolicy.maxTitle)
        let startKey = try GoalCycleCalendar.mondayKey(containing: newStartDate, in: timeZone)
        func visible(_ ref: GoalDocumentRef) -> Bool {
            mountedLibraryIDs?.contains(ref.library) ?? true
        }

        let draft = GoalCycle(
            title: title, theme: source.theme, timeZoneID: timeZone.identifier, startWeekKey: startKey,
            executionWeeks: source.executionWeeks, reviewWeeks: source.reviewWeeks, status: .draft,
            visionSummary: source.visionSummary, visionNoteKey: source.visionNoteKey.flatMap { visible($0) ? $0 : nil },
            resourceAssumptions: source.resourceAssumptions, checkpointWeeks: source.checkpointWeeks,
            referenceExecutionPercent: source.referenceExecutionPercent, sourceCycleID: source.id,
            createdAt: now, updatedAt: now
        )
        let allowedProjects = Set(snapshots.filter {
            $0.isVisibleInCurrentScope && !$0.isRestrictedByScope && !$0.isMissing
        }.compactMap(\.projectID))
        var goalMap = [UUID: UUID]()
        var created = [GoalItem]()
        for (index, old) in selected.enumerated() {
            let milestones: [GoalMilestone] = includeMilestones ? old.milestones.map {
                GoalMilestone(
                    weekIndex: $0.weekIndex, title: $0.title, expectedValue: $0.expectedValue,
                    expectedLabel: $0.expectedLabel, acceptanceCriteria: $0.acceptanceCriteria,
                    required: $0.required
                )
            } : []
            let goal = GoalItem(
                cycleID: draft.id, title: old.title, domain: old.domain, sortOrder: index,
                expectedOutcome: old.expectedOutcome, acceptanceCriteria: old.acceptanceCriteria,
                description: old.description, targetWeek: old.targetWeek,
                motivation: old.motivation, willingInvestment: old.willingInvestment, tradeoffs: old.tradeoffs,
                primaryMetric: freshMetric(old.primaryMetric), supplementalMetrics: old.supplementalMetrics.map(freshMetric),
                milestones: milestones,
                dependenciesNote: includeStrategies ? old.dependenciesNote : "",
                blockerNote: includeStrategies ? old.blockerNote : "",
                contingencyNote: includeStrategies ? old.contingencyNote : "",
                materialKeys: old.materialKeys.filter(visible),
                linkedProjectIDs: old.linkedProjectIDs.filter { allowedProjects.contains($0) },
                createdAt: now, updatedAt: now
            )
            goalMap[old.id] = goal.id
            created.append(goal)
        }
        let saved = try goalStore.mutate(expectedRevision: generation) { doc, timestamp in
            doc.cycles.append(draft)
            doc.goals.append(contentsOf: created)
            for candidate in rows where candidate.row.eligibility == .eligible {
                guard let item = candidate.item else { throw GoalArchivePolicy.stale }
                var linked = Set<UUID>()
                for link in candidate.links where linked.insert(link.goalID).inserted {
                    guard let goalID = goalMap[link.goalID] else { throw GoalArchivePolicy.stale }
                    _ = try GoalStore.applyTaskLink(
                        item, toGoal: goalID, isPrimary: link.goalID == candidate.row.sourceGoalID,
                        sourceDocumentKey: link.sourceDocumentKey?.entryKey, sourceLine: link.sourceLine,
                        isKeyAction: link.isKeyAction, in: &doc, at: timestamp
                    )
                }
            }
        }
        return GoalInheritanceResult(
            newCycle: draft, createdGoals: created, carriedLinks: saved.links.filter { $0.cycleID == draft.id },
            skippedRows: rows.map(\.row).filter { $0.eligibility != .eligible }
        )
    }
}

struct GoalInheritanceSheet: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let sourceCycle: GoalCycle
    let onCreated: (GoalCycle, [GoalInheritanceTaskRow]) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum Sizing {
        static let width: CGFloat = 560
        static let height: CGFloat = 520
    }

    private struct Input: Equatable {
        let plan: UUID
        let goals: UUID
        let mounted: Set<UUID>
        let omniEnabled: Bool
        let zone: TimeZone
        let scope: PlanWorkScope
        let readable: Bool
    }

    @UIState private var newTitle: String
    @UIState private var startDate: Date
    @UIState private var selectedGoalIDs: Set<UUID>
    @UIState private var includeMilestones = true
    @UIState private var includeStrategies = true
    @UIState private var selectedTaskIDs = Set<UUID>()
    @UIState private var input: Input?
    @UIState private var displayedRows = [GoalInheritanceTaskRow]()
    @UIState private var error: String?

    private var sourceGoals: [GoalItem] { goalStore.goals(in: sourceCycle.id) }
    private var currentInput: Input {
        Input(
            plan: planStore.generation, goals: goalStore.generation,
            mounted: Set(model.shelves.map(\.id)), omniEnabled: model.omniEnabled,
            zone: .current, scope: planStore.preferences.workScope,
            readable: planStore.issue == nil && goalStore.issue == nil
        )
    }

    private func snapshots(_ state: Input) throws -> [GoalTaskSnapshot] {
        try GoalStore.taskSnapshots(
            from: planStore.items, preferences: planStore.preferences, catalog: planStore.catalog,
            omniEnabled: state.omniEnabled, mountedLibraryIDs: state.mounted,
            weekWindow: nil, now: goalStore.clock()
        )
    }

    private func updateRows(selectEligible: Bool) {
        guard let input, input == currentInput else {
            displayedRows = []
            return
        }
        do {
            guard input.readable else { throw GoalArchivePolicy.unavailable }
            let tasks = try snapshots(input)
            displayedRows = GoalCycleInheritanceEngine.inspectCarryoverTasks(
                sourceCycleID: sourceCycle.id, links: goalStore.links,
                items: planStore.items, snapshots: tasks,
                selectedGoalIDs: selectedGoalIDs, mountedLibraryIDs: input.mounted
            )
            let eligible = Set(displayedRows.filter { $0.eligibility == .eligible }.map(\.taskID))
            selectedTaskIDs = selectEligible ? eligible : selectedTaskIDs.intersection(eligible)
            self.error = nil
        } catch {
            displayedRows = []
            self.error = error.localizedDescription
        }
    }

    init(
        model: Workspace, goalStore: GoalStore, planStore: PlanStore, sourceCycle: GoalCycle,
        onCreated: @escaping (GoalCycle, [GoalInheritanceTaskRow]) -> Void
    ) {
        self.model = model
        self.goalStore = goalStore
        self.planStore = planStore
        self.sourceCycle = sourceCycle
        self.onCreated = onCreated
        _newTitle = State(initialValue: "\(sourceCycle.title) · 下一周期")
        _startDate = State(initialValue: goalStore.clock())
        _selectedGoalIDs = State(initialValue: Set(goalStore.goals(in: sourceCycle.id).map(\.id)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("从归档创建下一周期草稿").font(.title3.weight(.semibold))
            Text("新周期保留选中的未完成任务。旧得分和工时留在原周期，原项目不变。")
                .font(.caption).foregroundStyle(Ink.secondary)
            HStack {
                TextField("新周期名称", text: $newTitle).textFieldStyle(.roundedBorder)
                DatePicker("起始周日期", selection: $startDate, displayedComponents: .date)
            }
            HStack(spacing: MistLayout.interval) {
                Toggle("继承里程碑模板（重置为待验收）", isOn: $includeMilestones).font(.caption)
                Toggle("继承策略与预案说明", isOn: $includeStrategies).font(.caption)
            }
            Text("勾选要继承的目标").font(.caption.weight(.semibold))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    ForEach(sourceGoals) { goal in
                        Toggle(goal.title, isOn: Binding(
                            get: { selectedGoalIDs.contains(goal.id) },
                            set: { enabled in
                                if enabled { selectedGoalIDs.insert(goal.id) } else { selectedGoalIDs.remove(goal.id) }
                                updateRows(selectEligible: false)
                            }
                        ))
                        .font(.caption)
                    }
                }
            }

            Divider()
            Text("核对所选目标的关联任务").font(.caption.weight(.semibold))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    ForEach(input == currentInput ? displayedRows : []) { row in
                        HStack {
                            Toggle(isOn: Binding(
                                get: { selectedTaskIDs.contains(row.taskID) },
                                set: { if $0 { selectedTaskIDs.insert(row.taskID) } else { selectedTaskIDs.remove(row.taskID) } }
                            )) {
                                Text(verbatim: row.title).font(.caption)
                            }
                            .disabled(row.eligibility != .eligible)
                            Spacer()
                            Text(row.eligibility.label).font(.caption2).foregroundStyle(row.eligibility == .eligible ? Ink.accent : Ink.secondary)
                        }
                    }
                }
            }

            if input != currentInput {
                Text("资料范围、时区或计划已变化，请重新打开继承窗口核对。").font(.caption).foregroundStyle(.red)
            } else if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("生成下期草稿", action: save)
                    .mistPrimaryAction()
                    .disabled(selectedGoalIDs.isEmpty || input != currentInput)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(minWidth: Sizing.width, minHeight: Sizing.height)
        .onChange(of: currentInput) { _, _ in
            displayedRows = []
            input = nil
        }
        .onAppear {
            guard input == nil else { return }
            input = currentInput
            updateRows(selectEligible: true)
        }
    }

    private func save() {
        do {
            guard let input, input.readable, input == currentInput else { throw GoalArchivePolicy.stale }
            try planStore.checkRevision(input.plan)
            let result = try GoalCycleInheritanceEngine.createInheritedDraft(
                from: sourceCycle.id, newTitle: newTitle, newStartDate: startDate, timeZone: input.zone,
                selectedGoalIDs: selectedGoalIDs, includeMilestones: includeMilestones, includeStrategies: includeStrategies,
                selectedTaskIDs: selectedTaskIDs, items: planStore.items, snapshots: snapshots(input),
                mountedLibraryIDs: input.mounted, expectedRevision: input.goals, in: goalStore
            )
            onCreated(result.newCycle, result.skippedRows)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
