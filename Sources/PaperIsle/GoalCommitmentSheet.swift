import SwiftUI
import Combine
import IsleCore
import IslePlanning

/// Dual-section weekly confirmation preview sheet (Section 08 / B01 / B02 / B04).
/// Section 1: Whole-week plan confirmation (existing WeekBaselineArchive).
/// Section 2: Weekly goal commitments (independent GoalArchive).
/// Either section can be committed independently; canceling writes nothing.
struct GoalCommitmentSheet: View {
    @ObservedObject var model: Workspace
    @ObservedObject var planStore: PlanStore
    @ObservedObject var goalStore: GoalStore
    let cycle: GoalCycle
    let weekWindow: GoalWeekWindow
    let omniEnabled: Bool
    let onCompleted: (GoalMultiStepReceipt) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var wholeWeekPreview: WeekPlanConfirmation?
    @UIState private var wholeWeekError: String?
    @UIState private var submitWholeWeek = true

    @UIState private var candidates = [GoalCommitmentCandidate]()
    @UIState private var selectedIDs = Set<UUID>()
    @UIState private var conditions = [UUID: GoalCommitmentCondition]()
    @UIState private var submitCommitments = true
    @UIState private var conflicts = [GoalCommitmentConflict]()
    @UIState private var stamp: GoalConfirmationStamp?
    @UIState private var replacingID: UUID?
    @UIState private var adjustmentReason = ""
    @UIState private var replacementChoices = [Replacement]()
    @UIState private var hasExisting = false
    @UIState private var wholeWeekDone = false
    @UIState private var commitmentsDone = false
    @UIState private var needsRefresh = false

    private struct Replacement: Identifiable {
        let id: UUID
        let title: String
    }

    private var mounted: Set<UUID> { Set(model.shelves.map(\.id)) }
    private var previewCurrent: Bool {
        guard !needsRefresh, let stamp else { return false }
        return stamp.cycleID == cycle.id && stamp.window == weekWindow &&
            stamp.planRevision == planStore.generation && stamp.goalRevision == goalStore.generation &&
            stamp.omniEnabled == model.omniEnabled && stamp.mounted == mounted &&
            stamp.zone == .current && planStore.issue == nil && goalStore.issue == nil
    }

    @UIState private var zoneWarning: String?
    @UIState private var receipt: GoalMultiStepReceipt?
    @UIState private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            HStack {
                Label("周确认 · 第 \(weekWindow.index) 周（\(weekWindow.weekKey) 起）", systemImage: "checkmark.shield")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text("整周计划与目标承诺各自提交").font(.caption).foregroundStyle(Ink.secondary)
            }
            .padding(PlannerLayout.margin)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    if let zoneWarning {
                        Label(zoneWarning, systemImage: "globe")
                            .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                            .padding(MistLayout.gap)
                            .background(PlanCalendarLayout.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    }
                    if previewCurrent {
                        wholeWeekSection
                        goalCommitmentsSection.disabled(commitmentsDone)
                    } else if zoneWarning == nil {
                        Text(WeekBaselinePolicy.confirmationStale.message)
                            .font(.callout).foregroundStyle(PlanCalendarLayout.amber)
                    }
                    if let receipt {
                        receiptBanner(receipt)
                    }
                    if let errorMessage {
                        Text(errorMessage).font(.caption).foregroundStyle(.red)
                    }
                }
                .padding(PlannerLayout.margin)
            }
            .background(Ink.paper)

            Divider()
            HStack {
                Text(receipt == nil ? "取消预览不会写入任何排期、基线或承诺。" : "关闭不会撤销已确认的分区。")
                    .font(.caption).foregroundStyle(Ink.secondary)
                Spacer()
                if !previewCurrent {
                    Button("重新核对") { loadPreview() }
                }
                Button(receipt == nil ? "取消" : "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(receipt == nil ? "提交所选确认" : "重试未完成分区") { commit() }
                    .mistPrimaryAction()
                    .disabled(cannotSubmit)
            }
            .padding(PlannerLayout.margin)
        }
        .frame(width: 660, height: 560)
        .mistSheet().foregroundStyle(Ink.primary)
        .onAppear { loadPreview() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in needsRefresh = true }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in needsRefresh = true }
    }

    private var willConfirmWeek: Bool {
        !wholeWeekDone && submitWholeWeek && wholeWeekPreview != nil && wholeWeekPreview?.confirmedAt == nil
    }

    private var willConfirmGoals: Bool {
        !commitmentsDone && submitCommitments && !selectedIDs.isEmpty
    }

    private var cannotSubmit: Bool {
        guard previewCurrent, willConfirmWeek || willConfirmGoals else { return true }
        if willConfirmGoals {
            if !conflicts.isEmpty { return true }
            if replacingID != nil && (selectedIDs.count != 1 || adjustmentReason.clean.isEmpty ||
                adjustmentReason.count > GoalCyclePolicy.maxShortText) { return true }
            for draft in buildDrafts() where (try? draft.condition.validate()) == nil { return true }
        }
        return false
    }

    private var wholeWeekSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text("分区一：整周计划（原计划复盘口径）").font(.headline)
                Spacer()
                if let preview = wholeWeekPreview {
                    if preview.confirmedAt != nil || wholeWeekDone {
                        Label("已确认（保持不变）", systemImage: "checkmark.circle.fill")
                            .font(.caption).foregroundStyle(Ink.completion)
                    } else {
                        Toggle("本次提交整周计划", isOn: $submitWholeWeek).toggleStyle(.checkbox)
                    }
                }
            }
            if let preview = wholeWeekPreview {
                Text("整周 \(preview.count) 项 · 已知安排 \(PlanTimeModel.formatMinutes(preview.minutes)) · 未估时 \(preview.missing) 项")
                    .font(.callout).monospacedDigit()
                Text("覆盖工作范围内的整周任务，包含临时筛选隐藏的项目。每周仅确认一次。")
                    .font(.caption).foregroundStyle(Ink.secondary)
            } else if let wholeWeekError {
                Text(wholeWeekError).font(.caption).foregroundStyle(PlanCalendarLayout.amber)
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private var goalCommitmentsSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text("分区二：本周目标承诺").font(.headline)
                Spacer()
                Toggle("本次提交目标承诺（已选 \(selectedIDs.count) 项）", isOn: $submitCommitments)
                    .toggleStyle(.checkbox)
            }
            Text("仅确认尚未完成的关键行动；未排足时间的行动可确认但单列时间风险；没有要承诺的行动不生成空确认。")
                .font(.caption).foregroundStyle(Ink.secondary)

            if hasExisting && weekWindow.contains(goalStore.clock()) && !commitmentsDone {
                Text("本周已确认，新增行动只计额外贡献。调整方向时保留原承诺与原因。")
                    .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                if !replacementChoices.isEmpty {
                    Picker("调整方向", selection: $replacingID) {
                        Text("仅追加额外贡献").tag(Optional<UUID>.none)
                        ForEach(replacementChoices) { choice in
                            Text(verbatim: choice.title).tag(Optional(choice.id))
                        }
                    }
                    if replacingID != nil {
                        TextField("填写调整原因，并只勾选一项替代行动", text: $adjustmentReason)
                    }
                }
            }
            if !conflicts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(conflicts) { conflict in
                        Label(conflict.message, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.red)
                    }
                    HStack {
                        Button("仅保留父任务（整体交付）") { resolveConflicts(.keepParentOnly) }.font(.caption)
                        Button("仅保留子任务（逐项核对）") { resolveConflicts(.keepChildrenOnly) }.font(.caption)
                    }
                }
                .padding(MistLayout.gap)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }

            if candidates.isEmpty {
                Text("暂无新增候选行动。可在目标详情中关联任务或从本周重点带入。")
                    .font(.caption).foregroundStyle(Ink.secondary)
            } else {
                ForEach(candidates) { cand in
                    let isSelected = selectedIDs.contains(cand.id)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Toggle(isOn: Binding(
                                get: { isSelected },
                                set: { checked in
                                    if checked { selectedIDs.insert(cand.id) } else { selectedIDs.remove(cand.id) }
                                    recomputeConflicts()
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: cand.task.title).font(.callout.weight(.medium))
                                    HStack(spacing: 6) {
                                        Text(cand.goalTitle).font(.caption2).foregroundStyle(Ink.accent)
                                        Text(cand.reasons.joined(separator: " · ")).font(.caption2).foregroundStyle(Ink.secondary)
                                        Text(cand.estimatedMinutes.map { "估时 \(PlanTimeModel.formatMinutes($0))" } ?? "未估时")
                                            .font(.caption2).foregroundStyle(Ink.secondary)
                                        Text("已排 \(PlanTimeModel.formatMinutes(cand.scheduledInWeekMinutes))")
                                            .font(.caption2).foregroundStyle(Ink.secondary)
                                        if let risk = cand.unscheduledRiskMinutes {
                                            Text("未排足 \(risk) 分钟").font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                                        }
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                            Spacer()
                            if isSelected {
                                conditionMenu(for: cand)
                            }
                        }
                        if isSelected {
                            conditionEditor(for: cand)
                        }
                    }
                    .padding(MistLayout.gap)
                    .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                }
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func conditionMenu(for cand: GoalCommitmentCandidate) -> some View {
        let current = conditions[cand.id] ?? cand.defaultCondition
        return Menu(current.label) {
            Button("任务完成") { conditions[cand.id] = .taskCompletion }
            Button("阶段交付（需验收）") {
                conditions[cand.id] = .stageDelivery(criteria: "", requiresEvidence: true)
            }
            if cand.task.localRepeat != nil {
                Button("达到次数") {
                    conditions[cand.id] = .repeatCount(target: GoalCyclePolicy.repeatTargetRange.lowerBound)
                }
            }
        }
        .font(.caption).fixedSize()
    }

    @ViewBuilder
    private func conditionEditor(for candidate: GoalCommitmentCandidate) -> some View {
        switch conditions[candidate.id] ?? candidate.defaultCondition {
        case .stageDelivery(let criteria, _):
            TextField("阶段验收要求（必填）", text: Binding(
                get: { criteria },
                set: { conditions[candidate.id] = .stageDelivery(criteria: $0, requiresEvidence: true) }
            ))
        case .repeatCount(let target):
            Stepper("本周同一系列完成 \(target) 次", value: Binding(
                get: { target },
                set: { conditions[candidate.id] = .repeatCount(target: $0) }
            ), in: GoalCyclePolicy.repeatTargetRange)
        case .taskCompletion:
            EmptyView()
        }
    }

    private func statusLabel(_ status: GoalMultiStepReceipt.StepStatus) -> String {
        switch status {
        case .notSelected: "未选"
        case .pending: "待确认"
        case .succeeded: "已确认"
        case .failedRetryable: "失败，待重试"
        }
    }

    private func receiptBanner(_ r: GoalMultiStepReceipt) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("整周计划 · \(statusLabel(r.primaryArtifactStatus))    目标承诺 · \(statusLabel(r.linkArtifactStatus))")
                .font(.caption.weight(.medium))
            if let date = r.weekPlanConfirmedAt {
                Text("整周计划已于 \(date.formatted()) 确认").font(.caption)
            }
            if r.goalCommitmentCount > .zero {
                Text("新增目标承诺 \(r.goalCommitmentCount) 项").font(.caption)
            }
            if let err = r.errorMessage {
                Text(err).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func loadPreview() {
        let previous = selectedIDs
        let previousReplacement = replacingID
        let previousReason = adjustmentReason
        let oldConditions = conditions
        let oldIdentities = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, GoalExecutionKey($0.task)) })
        let oldGoals = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0.goalID) })
        let isRefresh = stamp != nil || receipt != nil
        if isRefresh { goalStore.reload() }
        stamp = nil
        zoneWarning = nil
        needsRefresh = false
        wholeWeekError = nil
        errorMessage = nil
        wholeWeekPreview = nil
        candidates.removeAll()
        selectedIDs.removeAll()
        conditions.removeAll()
        conflicts.removeAll()
        replacementChoices.removeAll()
        replacingID = nil
        adjustmentReason = ""
        hasExisting = false
        do {
            stamp = try GoalConfirmationStamp.capture(
                cycle: cycle, window: weekWindow, planStore: planStore, goalStore: goalStore,
                omniEnabled: model.omniEnabled, mounted: mounted)
        } catch {
            zoneWarning = error.localizedDescription
            return
        }
        do {
            let preview = try planStore.previewWeekConfirmation(focus: weekWindow.start, omniEnabled: model.omniEnabled)
            guard preview.start == weekWindow.start else { throw GoalConfirmationStamp.mismatchedWeek }
            wholeWeekPreview = preview
            submitWholeWeek = preview.confirmedAt == nil && !wholeWeekDone && (!isRefresh || submitWholeWeek)
        } catch {
            wholeWeekError = error.localizedDescription
            submitWholeWeek = false
        }
        guard !commitmentsDone else { return }
        do {
            let existing = goalStore.commitments(in: cycle.id, weekIndex: weekWindow.index)
            hasExisting = !existing.isEmpty
            let visible = GoalTaskAccess.visibleItems(model: model, store: planStore)
            let byExecution = Dictionary(grouping: visible, by: GoalExecutionKey.init)
            replacementChoices = existing.compactMap { item in
                guard item.status == .active, item.countsInDenominator,
                      let matches = byExecution[GoalExecutionKey(item.origin, item.reviewIdentity)],
                      matches.count == 1, let task = matches.first, task.isUnfinished else { return nil }
                return Replacement(id: item.id, title: task.title)
            }
            if let previousReplacement, replacementChoices.contains(where: { $0.id == previousReplacement }) {
                replacingID = previousReplacement
                adjustmentReason = previousReason
            }
            candidates = try GoalDualConfirmationCoordinator.candidates(
                cycle: cycle, weekWindow: weekWindow, goalStore: goalStore, planStore: planStore,
                omniEnabled: model.omniEnabled, mountedLibraryIDs: mounted
            )
            if !isRefresh {
                let picks = candidates.filter {
                    $0.reasons.contains(GoalCandidateReason.focus.label) ||
                    $0.reasons.contains(GoalCandidateReason.roadmap.label)
                }.prefix(WeekFocusModel.maxItems)
                selectedIDs = Set(picks.map(\.id))
            }
            for cand in candidates {
                if isRefresh && previous.contains(cand.id) && oldGoals[cand.id] == cand.goalID &&
                    oldIdentities[cand.id] == GoalExecutionKey(cand.task) {
                    selectedIDs.insert(cand.id)
                    conditions[cand.id] = oldConditions[cand.id]
                } else {
                    conditions[cand.id] = cand.defaultCondition
                }
            }
            recomputeConflicts()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func buildDrafts() -> [GoalCommitmentDraftItem] {
        candidates.filter { selectedIDs.contains($0.id) }.map { cand in
            GoalCommitmentDraftItem(
                id: cand.id,
                goalID: cand.goalID,
                taskID: cand.task.id,
                reviewIdentity: cand.task.reviewIdentity,
                origin: GoalStore.sourceOrigin(for: cand.task.origin),
                remoteID: cand.task.remoteID,
                repeatSeriesID: cand.task.localRepeat?.seriesID,
                condition: conditions[cand.id] ?? cand.defaultCondition,
                candidateReasons: cand.reasons,
                unscheduledRiskMinutes: cand.unscheduledRiskMinutes
            )
        }
    }

    private func currentSnapshots() -> [GoalTaskSnapshot] {
        let mounted = Set(model.shelves.map(\.id))
        return (try? GoalStore.taskSnapshots(
            from: planStore.items, preferences: planStore.preferences, catalog: planStore.catalog,
            omniEnabled: model.omniEnabled, mountedLibraryIDs: mounted, weekWindow: weekWindow, now: goalStore.clock()
        )) ?? []
    }

    private func recomputeConflicts() {
        let snaps = currentSnapshots()
        let tasksByID = Dictionary(uniqueKeysWithValues: snaps.map { ($0.id, $0) })
        let existing = goalStore.commitments(in: cycle.id, weekIndex: weekWindow.index)
        conflicts = GoalSettlementEngine.detectConflicts(
            drafts: buildDrafts(), existingCommitments: existing, tasksByID: tasksByID
        )
    }

    private func resolveConflicts(_ choice: GoalParentChildResolution) {
        let snaps = currentSnapshots()
        let tasksByID = Dictionary(uniqueKeysWithValues: snaps.map { ($0.id, $0) })
        let resolved = GoalSettlementEngine.resolveConflicts(
            drafts: buildDrafts(), tasksByID: tasksByID, parentChildChoice: choice
        )
        selectedIDs = Set(resolved.map(\.taskID))
        recomputeConflicts()
    }

    private func commit() {
        guard !cannotSubmit, let stamp else { return }
        errorMessage = nil
        let result = GoalDualConfirmationCoordinator.commitDual(
            confirmWholeWeek: willConfirmWeek, weekPreview: wholeWeekPreview,
            confirmGoalCommitments: willConfirmGoals, cycleID: cycle.id, weekIndex: weekWindow.index,
            drafts: buildDrafts(), tasks: currentSnapshots(),
            planStore: planStore, goalStore: goalStore, omniEnabled: model.omniEnabled,
            expectedGoalRevision: stamp.goalRevision, previewStamp: stamp, mounted: mounted,
            replacing: replacingID, reason: adjustmentReason)
        receipt = result
        if result.primaryArtifactStatus == .succeeded {
            wholeWeekDone = true
            submitWholeWeek = false
        }
        if result.linkArtifactStatus == .succeeded {
            commitmentsDone = true
            submitCommitments = false
        }
        onCompleted(result)
        if result.errorMessage == nil {
            dismiss()
        } else {
            needsRefresh = true
        }
    }
}
