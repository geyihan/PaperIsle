import SwiftUI
import IsleCore
import IslePlanning

/// Phase 4 weekly review panel following Section 11 exact reading order:
/// 1. Data scope, gaps, and distinct source labels
/// 2. Weekly confirmed commitments vs actual outcomes + extra completions + auditable revisions
/// 3. Stage expectations, metric observations & target adjustment / pause / terminate controls
/// 4. Time reconciliation (project original minutes vs primary-goal attributed hours)
/// 5. Evidence-based review prompts (no automatic efficiency attribution)
/// 6. Weekly decision («继续 / 调整 / 停止»), settlement confirmation, and next-week handoff.
struct GoalWeekReviewPanel: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let weekWindow: GoalWeekWindow
    let openTask: (PlanItem) -> Void
    let openWeekGrid: (Date) -> Void
    let openDocument: (EntryKey) -> Void

    @UIState private var feedback: String?

    var body: some View {
        GoalWeekReader(model: model, store: planStore, goalStore: goalStore, cycle: cycle,
                       week: weekWindow, detailed: true) { readout in
            GoalWeekReviewContent(model: model, goalStore: goalStore, planStore: planStore, cycle: cycle,
                                  weekWindow: weekWindow, openTask: openTask, openWeekGrid: openWeekGrid,
                                  readout: readout, feedback: $feedback)
                .id(weekWindow)
        }
        .onChange(of: weekWindow) { _, _ in feedback = nil }
        .onChange(of: cycle.id) { _, _ in feedback = nil }
    }
}

private struct GoalWeekReviewContent: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let weekWindow: GoalWeekWindow
    let openTask: (PlanItem) -> Void
    let openWeekGrid: (Date) -> Void
    let readout: GoalWeekReadout
    @Binding var feedback: String?
    @UIState private var editingAction: GoalCommitmentChange?

    @UIState private var decisionAction: GoalReviewAction = .continue
    @UIState private var decisionGoalID: UUID?
    @UIState private var decisionReason = ""
    @UIState private var reviewNote = ""
    @UIState private var adjustingGoal: GoalItem?
    @UIState private var observingGoal: GoalItem?
    @UIState private var statusChangeGoal: (goal: GoalItem, targetStatus: GoalStatus)?
    @UIState private var revisingCommitment: GoalCommitmentEvaluation?
    @UIState private var errorMessage: String?

    private var readOnly: Bool { cycle.status == .archived }
    private var cutoff: Date { min(weekWindow.endExclusive, cycle.endedEarlyAt ?? weekWindow.endExclusive) }
    private var canSettle: Bool {
        !readOnly && existingSettlement == nil && !readout.summary.items.isEmpty &&
            cutoff > weekWindow.start && goalStore.clock() >= cutoff
    }

    private var cycleGoals: [GoalItem] {
        goalStore.goals(in: cycle.id)
    }

    private var existingSettlement: GoalWeekSettlement? {
        goalStore.settlement(in: cycle.id, weekIndex: weekWindow.index)
    }

    private var weekSummary: GoalWeekExecutionSummary { readout.summary }
    private var evaluationsByGoal: [UUID: GoalEvaluation] { readout.evaluations }
    private var goalMinutesByGoalID: [UUID: Int] { readout.minutesByGoal }
    private var totalActualMinutesInWeek: Int { readout.totalMinutes }

    private func validateAccess() throws {
        try readout.key.validate(model: model, store: planStore, goalStore: goalStore, cycle: cycle)
    }

    private func openVisibleTask(_ task: PlanItem) {
        do {
            try validateAccess()
            openTask(task)
        } catch { errorMessage = error.localizedDescription }
    }

    private var prompts: [GoalReviewPrompt] {
        let summary = weekSummary
        var unscheduledByGoal = [UUID: Int]()
        for entry in summary.items where entry.verdict != .fulfilled && entry.verdict != .restricted {
            if let snap = readout.snapshots.first(where: {
                $0.origin == entry.commitment.origin && $0.reviewIdentity == entry.commitment.reviewIdentity
            }), !snap.isMissing, snap.scheduledMinutesInWeek == .zero {
                unscheduledByGoal[entry.commitment.goalID, default: 0] += 1
            }
        }
        var missingMaterials = [UUID: Int]()
        for goal in cycleGoals {
            let missing = goal.materialKeys.filter { model.materialEntry($0.entryKey) == nil }.count
            if missing > 0 { missingMaterials[goal.id] = missing }
        }
        return GoalSettlementEngine.reviewPrompts(
            goals: cycleGoals,
            evaluations: evaluationsByGoal,
            weekSummary: summary,
            unscheduledCommitmentTaskCountByGoal: unscheduledByGoal,
            goalActualMinutesByGoal: goalMinutesByGoalID,
            missingMaterialCountByGoal: missingMaterials,
            currentWeekIndex: weekWindow.index
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            scopeHeaderSection
            commitmentsSection
            stageExpectationsSection
            timeReconciliationSection
            if !prompts.isEmpty {
                evidencePromptsSection
            }
            decisionAndSettlementSection
        }
        .sheet(item: $editingAction) { action in
            GoalCommitmentChangeSheet(model: model, planStore: planStore, goalStore: goalStore,
                                      cycle: cycle, readout: readout, action: action) { feedback = $0 }
        }
        .sheet(item: $adjustingGoal) { goal in
            GoalAdjustTargetSheet(goalStore: goalStore, cycle: cycle, goal: goal)
        }
        .sheet(item: $observingGoal) { goal in
            GoalObservationSheet(goalStore: goalStore, cycle: cycle, goal: goal, metric: goal.primaryMetric)
        }
        .sheet(item: $revisingCommitment) { entry in
            GoalSettlementRevisionSheet(
                goalStore: goalStore,
                cycle: cycle,
                weekIndex: weekWindow.index,
                entry: entry,
                revision: readout.key.goals,
                validateAccess: validateAccess
            ) {
                feedback = "已追加第 \(weekWindow.index) 周结算修订（保留历史版本）。"
            }
        }
        .sheet(isPresented: Binding(
            get: { statusChangeGoal != nil },
            set: { if !$0 { statusChangeGoal = nil } }
        )) {
            if let payload = statusChangeGoal {
                GoalStatusDispositionSheet(
                    goalStore: goalStore,
                    planStore: planStore,
                    cycle: cycle,
                    goal: payload.goal,
                    targetStatus: payload.targetStatus,
                    readout: readout,
                    validateAccess: validateAccess
                ) { msg in
                    feedback = msg
                    statusChangeGoal = nil
                }
            }
        }
    }

    // MARK: - 1. Scope & Source Separation (Section 11.1)

    private var scopeHeaderSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("第 \(weekWindow.index) 周复盘（\(weekWindow.weekKey)）").font(.headline)
                if let settled = existingSettlement {
                    Label("已结算 · v\(settled.version)", systemImage: "checkmark.seal.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(Ink.completion)
                } else {
                    Label(readOnly ? "归档只读" : (canSettle ? "待结算" : "本周暂计"), systemImage: "clock")
                        .font(.caption.weight(.medium)).foregroundStyle(PlanCalendarLayout.amber)
                }
                Spacer()
                if !readOnly {
                    Button("安排到下周…") { openWeekGrid(weekWindow.endExclusive) }
                        .font(.caption)
                        .help("打开下周时间网格规划未完成任务，不会自动生成下周目标承诺")
                }
            }

            // Explicit source attribution chips
            HStack(spacing: 8) {
                sourceChip("目标周承诺 · goals.json")
                sourceChip("原计划复盘 · WeekBaselineArchive")
                sourceChip("手写周快照 · WeekSnapshot（各自独立）")
            }

            HStack(spacing: MistLayout.interval) {
                Text("当前周期目标：\(cycleGoals.count) 项")
                Text("已完成未计时任务：\(readout.unlogged) 项")
                if weekSummary.clearedRemoteEvidence {
                    Text("已清除外部证据，仅保留本机口径").foregroundStyle(PlanCalendarLayout.amber)
                }
            }
            .font(.caption).foregroundStyle(Ink.secondary)

            if let feedback { Text(feedback).font(.caption).foregroundStyle(Ink.accent) }
            if let errorMessage { Text(errorMessage).font(.caption).foregroundStyle(.red) }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func sourceChip(_ title: String) -> some View {
        Text(title)
            .font(.caption2)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Ink.paper, in: Capsule())
            .foregroundStyle(Ink.secondary)
    }

    // MARK: - 2. Commitments vs Actual Outcomes (Section 11.2)

    private var commitmentsSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text("二、本周已确认行动与实际结果").font(.subheadline.weight(.semibold))
                Spacer()
                Text(weekSummary.state.fractionText)
                    .font(.headline.monospacedDigit())
                let rate = weekSummary.state.rateText
                if rate != GoalCyclePolicy.uncommittedMark {
                    Text(rate).font(.callout).foregroundStyle(Ink.accent)
                }
            }

            Group {
                let summary = weekSummary
                if summary.items.isEmpty {
                    Text("本周无已确认目标承诺（显示「—」）。").font(.caption).foregroundStyle(Ink.secondary)
                } else {
                    ForEach(summary.items) { entry in
                        commitmentRow(entry)
                    }
                }

                if !summary.extraAdditionCommitments.isEmpty {
                    Divider()
                    Text("周中新增 · 实时进展，未计入承诺分母")
                        .font(.caption.weight(.medium)).foregroundStyle(Ink.secondary)
                    ForEach(summary.extraAdditionCommitments) { entry in
                        commitmentRow(entry)
                    }
                }
                if !summary.extraCompletedTaskIDs.isEmpty {
                    Divider()
                    Text("临时完成与计划外贡献（单列展示，不计入承诺分母）：\(summary.extraCompletedTaskIDs.count) 项")
                        .font(.caption.weight(.medium)).foregroundStyle(Ink.secondary)
                    ForEach(summary.extraCompletedTaskIDs, id: \.self) { tid in
                        if let task = readout.visibleTasks[tid] {
                            HStack {
                                Image(systemName: "sparkles").font(.caption2).foregroundStyle(Ink.secondary)
                                Text(verbatim: task.title).font(.caption)
                                Spacer()
                                Button("查看") { openVisibleTask(task) }.font(.caption2)
                            }
                        }
                    }
                }
            }

            if let settled = existingSettlement, !settled.revisions.isEmpty {
                Divider()
                Text("结算修订记录（追加保留）").font(.caption.weight(.semibold))
                ForEach(settled.revisions) { rev in
                    Text("v\(rev.version)：\(rev.previousVerdict.label) → \(rev.newVerdict.label)（\(rev.reason)）")
                        .font(.caption2).foregroundStyle(Ink.secondary)
                }
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func commitmentRow(_ entry: GoalCommitmentEvaluation) -> some View {
        let task = readout.task(for: entry.commitment)
        let goalTitle = cycleGoals.first(where: { $0.id == entry.commitment.goalID })?.title ?? "目标"
        return HStack(alignment: .top, spacing: MistLayout.gap) {
            Image(systemName: entry.verdict == .fulfilled ? "checkmark.circle.fill" : (entry.verdict == .missed ? "xmark.circle" : "questionmark.circle"))
                .foregroundStyle(entry.verdict == .fulfilled ? Ink.completion : (entry.verdict == .missed ? PlanCalendarLayout.amber : Ink.secondary))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.verdict == .restricted ? "权限受限任务" : (task?.title ?? "原任务已失联"))
                        .font(.callout.weight(.medium))
                    Text(goalTitle).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Ink.paper, in: Capsule()).foregroundStyle(Ink.secondary)
                }
                Text(entry.evidenceNote).font(.caption).foregroundStyle(Ink.secondary)
                if let reason = entry.commitment.adjustmentReason {
                    Text("已调整 · 原承诺保留在分母中 · " + reason)
                        .font(.caption2).foregroundStyle(Ink.secondary)
                }
                if let sub = entry.subsequentStatusNote {
                    Text(sub).font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(entry.verdict.label).font(.caption.weight(.medium))
                HStack(spacing: 6) {
                    if let task, entry.verdict != .restricted {
                        Button(entry.verdict == .missed ? "未兑现 · 查看进展" : "打开任务") {
                            openVisibleTask(task)
                        }
                        .font(.caption2)
                    }
                    if !readOnly, task != nil {
                        commitmentActions(entry)
                    }
                }
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    @ViewBuilder private func commitmentActions(_ entry: GoalCommitmentEvaluation) -> some View {
        let commitment = entry.commitment
        let now = goalStore.clock()
        let stop = min(commitment.effectiveEnd, cutoff)
        if existingSettlement != nil {
            if commitment.countsInDenominator {
                Button("修订…") { revisingCommitment = entry }.font(.caption2)
            }
        } else if commitment.effectiveStart <= now, commitment.effectiveStart < stop {
            if case .stageDelivery = commitment.condition, commitment.status == .active, entry.verdict != .fulfilled {
                Button("验收阶段…") {
                    editingAction = GoalCommitmentChange(commitment: commitment, kind: .delivery)
                }.font(.caption2)
            }
            if now < stop, commitment.status == .active, commitment.countsInDenominator {
                Button("调整行动…") {
                    editingAction = GoalCommitmentChange(commitment: commitment, kind: .replacement)
                }.font(.caption2)
            }
        }
    }

    // MARK: - 3. Stage Expectations & Metric Observations (Section 11.3)

    private var stageExpectationsSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text("三、阶段目标、观测值与调整").font(.subheadline.weight(.semibold))
            ForEach(cycleGoals) { goal in
                goalStageRow(goal)
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func goalStageRow(_ goal: GoalItem) -> some View {
        let eval = evaluationsByGoal[goal.id]
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: goal.title).font(.callout.weight(.semibold))
                Text("[\(goal.status.label)]").font(.caption2).foregroundStyle(goal.status == .active ? Ink.accent : PlanCalendarLayout.amber)
                Spacer()
                Text(eval?.primary.primaryDisplay ?? GoalCyclePolicy.unrecordedMark)
                    .font(.callout.weight(.semibold)).monospacedDigit()
                if let orig = eval?.originalPrimary {
                    Text("原口径 \(orig.primaryDisplay)").font(.caption2).foregroundStyle(Ink.secondary)
                }
            }
            if let eval {
                Text(eval.primary.detailDisplay).font(.caption).foregroundStyle(Ink.secondary)
                if !eval.incompatibleSegments.isEmpty {
                    Text("口径变更分段：" + eval.incompatibleSegments.map { "\($0.periodLabel)：\($0.summary)" }.joined(separator: " ｜ "))
                        .font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                }
                if let stage = eval.nextStageExpectation, let gap = stage.gapDescription {
                    Text("阶段预期（第 \(stage.milestone.weekIndex) 周 · \(stage.milestone.title)）：\(gap)")
                        .font(.caption).foregroundStyle(stage.isDueThisWeek || stage.isPastDue ? PlanCalendarLayout.amber : Ink.secondary)
                }
                if eval.pendingDeliverableCount > 0 {
                    Text("尚有 \(eval.pendingDeliverableCount) 项成果待验证（未满足验收条件：\(goal.acceptanceCriteria)）")
                        .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                }
            }
            if !readOnly {
                HStack(spacing: MistLayout.gap) {
                    Button("记录观测…") { observingGoal = goal }.font(.caption)
                    Button("调整目标…") { adjustingGoal = goal }.font(.caption)
                        .disabled(cycle.status == .archived)
                    if goal.status == .active {
                        Button("暂停目标…") { statusChangeGoal = (goal, .paused) }.font(.caption)
                        Button("提前达成…") { statusChangeGoal = (goal, .achieved) }.font(.caption)
                        Button("终止投入…") { statusChangeGoal = (goal, .terminated) }.font(.caption)
                    } else if goal.status == .paused {
                        Button("恢复目标") {
                            do {
                                try validateAccess()
                                try goalStore.setGoalStatus(goalID: goal.id, status: .active,
                                    reason: "第 \(weekWindow.index) 周复盘恢复执行", expectedRevision: readout.key.goals)
                                feedback = "已恢复目标「\(goal.title)」，继续沿用原时间线。"
                            } catch { errorMessage = error.localizedDescription }
                        }.font(.caption)
                    }
                }
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    // MARK: - 4. Time Reconciliation (Section 11.4)

    private var timeReconciliationSection: some View {
        let goalSumMinutes = goalMinutesByGoalID.values.reduce(0, +)
        return VStack(alignment: .leading, spacing: 6) {
            Text("四、核对时间（项目原口径 vs 主归属目标工时）").font(.subheadline.weight(.semibold))
            Text("本周可核验总投入：\(formatMinutes(totalActualMinutesInWeek)) ｜ 明确关联目标投入（按主归属去重）：\(formatMinutes(goalSumMinutes))")
                .font(.callout.monospacedDigit())
            Text("项目周投入沿用现有「项目周目标」分钟口径；临时工作与目标相关允许交叉，两者不重复相加。")
                .font(.caption2).foregroundStyle(Ink.secondary)
            ForEach(cycleGoals) { goal in
                let mins = goalMinutesByGoalID[goal.id] ?? 0
                HStack {
                    Text(verbatim: goal.title).font(.caption)
                    Spacer()
                    Text(formatMinutes(mins)).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    // MARK: - 5. Evidence-Based Prompts (Section 11.5)

    private var evidencePromptsSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text("五、基于核验事实的提示").font(.subheadline.weight(.semibold))
            ForEach(prompts) { prompt in
                VStack(alignment: .leading, spacing: 2) {
                    Text(prompt.title).font(.callout.weight(.medium)).foregroundStyle(PlanCalendarLayout.amber)
                    Text(prompt.detail).font(.caption).foregroundStyle(Ink.secondary)
                    Text("建议：\(prompt.suggestedAction)").font(.caption2).foregroundStyle(Ink.accent)
                }
                .padding(MistLayout.gap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    // MARK: - 6. Weekly Decision & Settlement (Section 10 & 11.5)

    private var decisionAndSettlementSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text("六、周复盘决定与确认结算").font(.subheadline.weight(.semibold))

            if let settled = existingSettlement {
                if !settled.reviewNote.isEmpty {
                    Text("复盘记录：\(settled.reviewNote)").font(.callout)
                }
                if !settled.decisions.isEmpty {
                    ForEach(settled.decisions) { d in
                        let label = d.goalID.flatMap { gid in cycleGoals.first(where: { $0.id == gid })?.title } ?? "整周"
                        Text("[\(d.action.label)] \(label)：\(d.reason)").font(.caption)
                    }
                }
                Text("结算于 \(settled.settledAt.formatted(date: .abbreviated, time: .shortened)) · 后续改期、重开或删除独立周快照不会自动改分。")
                    .font(.caption2).foregroundStyle(Ink.secondary)
            } else if readOnly {
                Text("已归档，保留当时记录。").font(.caption).foregroundStyle(Ink.secondary)
            } else if weekSummary.items.isEmpty {
                Text("本周没有已确认行动，无需结算。").font(.caption).foregroundStyle(Ink.secondary)
            } else if !canSettle {
                Text("周内仅显示暂计。请在 \(cutoff.formatted(date: .abbreviated, time: .shortened)) 后核对并结算。")
                    .font(.caption).foregroundStyle(Ink.secondary)
            } else {
                HStack(spacing: MistLayout.gap) {
                    Picker("下一步决定", selection: $decisionAction) {
                        ForEach(GoalReviewAction.allCases, id: \.self) { act in
                            Text(act.label).tag(act)
                        }
                    }
                    .pickerStyle(.segmented).fixedSize()

                    Picker("适用对象", selection: $decisionGoalID) {
                        Text("整周安排").tag(UUID?.none)
                        ForEach(cycleGoals) { g in
                            Text(g.title).tag(UUID?.some(g.id))
                        }
                    }
                    .frame(maxWidth: 200)
                }
                TextField("决定理由（记录为什么继续、调整或停止）", text: $decisionReason)
                    .textFieldStyle(.roundedBorder)
                TextField("本周复盘笔记（选填）", text: $reviewNote, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Button("确认第 \(weekWindow.index) 周结算") {
                        errorMessage = nil
                        do {
                            try validateAccess()
                            guard canSettle else { throw GoalCyclePolicy.archiveStale }
                            var decisions = [GoalReviewDecision]()
                            let trimmedReason = decisionReason.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmedReason.isEmpty {
                                decisions.append(GoalReviewDecision(
                                    goalID: decisionGoalID,
                                    action: decisionAction,
                                    reason: trimmedReason,
                                    recordedAt: .now
                                ))
                            }
                            let settled = try goalStore.settleWeek(
                                cycleID: cycle.id,
                                weekIndex: weekWindow.index,
                                tasks: readout.snapshots,
                                decisions: decisions,
                                reviewNote: reviewNote,
                                expectedRevision: readout.key.goals
                            )
                            feedback = "已完成第 \(settled.weekIndex) 周结算（\(settled.fulfilledCount)/\(settled.totalCount)）。"
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .mistPrimaryAction()
                    .disabled(!canSettle)

                    Spacer()
                }
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func formatMinutes(_ minutes: Int) -> String {
        let h = minutes / PlanClock.minutesPerHour
        let m = minutes % PlanClock.minutesPerHour
        if h == 0 { return "\(m) 分钟" }
        if m == 0 { return "\(h) 小时" }
        return "\(h) 小时 \(m) 分钟"
    }
}

// MARK: - Auditable Settlement Revision Sheet (Section 10 / D09)

struct GoalSettlementRevisionSheet: View {
    @ObservedObject var goalStore: GoalStore
    let cycle: GoalCycle
    let weekIndex: Int
    let entry: GoalCommitmentEvaluation
    let revision: UUID
    let validateAccess: () throws -> Void
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var newVerdict: GoalSettlementVerdict
    @UIState private var reason = ""
    @UIState private var error: String?

    init(goalStore: GoalStore, cycle: GoalCycle, weekIndex: Int, entry: GoalCommitmentEvaluation,
         revision: UUID, validateAccess: @escaping () throws -> Void, onSaved: @escaping () -> Void) {
        self.goalStore = goalStore
        self.cycle = cycle
        self.weekIndex = weekIndex
        self.entry = entry
        self.revision = revision
        self.validateAccess = validateAccess
        self.onSaved = onSaved
        _newVerdict = State(initialValue: entry.verdict)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("追加第 \(weekIndex) 周结算修订").font(.title3.weight(.semibold))
            Text("纠错以追加修订处理，原结论、新结论、修订时间与理由都会保留。")
                .font(.caption).foregroundStyle(Ink.secondary)
            Picker("修订后结论", selection: $newVerdict) {
                Text("已兑现").tag(GoalSettlementVerdict.fulfilled)
                Text("未兑现").tag(GoalSettlementVerdict.missed)
                Text("未知 / 待核对").tag(GoalSettlementVerdict.unknown)
            }
            TextField("修订理由（必填）", text: $reason).textFieldStyle(.roundedBorder)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存修订") {
                    do {
                        try validateAccess()
                        _ = try goalStore.reviseWeekSettlement(
                            cycleID: cycle.id,
                            weekIndex: weekIndex,
                            commitmentID: entry.commitment.id,
                            newVerdict: newVerdict,
                            reason: reason,
                            expectedRevision: revision
                        )
                        onSaved()
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
                .mistPrimaryAction()
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 440)
    }
}

// MARK: - Goal Pause / Achieve / Terminate Disposition Sheet (Section 11 / C06)

struct GoalStatusDispositionSheet: View {
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let goal: GoalItem
    let targetStatus: GoalStatus
    let readout: GoalWeekReadout
    let validateAccess: () throws -> Void
    let onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var reason = ""
    @UIState private var unlinkIDs = Set<UUID>()
    @UIState private var error: String?

    private var activeLinkedTasks: [PlanItem] {
        let linked = goalStore.links(for: cycle.id).filter { $0.goalID == goal.id }
        return linked.compactMap { link in
            guard let task = readout.visibleTasks[link.taskID],
                  task.reviewIdentity == link.reviewIdentity,
                  GoalStore.sourceOrigin(for: task.origin) == link.origin,
                  task.isUnfinished else { return nil }
            return task
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("\(targetStatus.label)：\(goal.title)").font(.title3.weight(.semibold))
            Text(statusExplanation).font(.caption).foregroundStyle(Ink.secondary)
            TextField("说明原因（必填）", text: $reason).textFieldStyle(.roundedBorder)

            if (targetStatus == .terminated || targetStatus == .achieved) && !activeLinkedTasks.isEmpty {
                Divider()
                Text("遗留未完成任务处置（绝不自动删除或取消原任务/项目）").font(.callout.weight(.medium))
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(activeLinkedTasks) { task in
                            Toggle(isOn: Binding(
                                get: { unlinkIDs.contains(task.id) },
                                set: { if $0 { unlinkIDs.insert(task.id) } else { unlinkIDs.remove(task.id) } }
                            )) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: task.title).font(.caption)
                                    Text(unlinkIDs.contains(task.id) ? "将解除目标关联（原任务保持不变）" : "保留原任务与目标关联（可在归档时带入下期）")
                                        .font(.caption2).foregroundStyle(Ink.secondary)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
            }

            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认\(targetStatus.label)") {
                    do {
                        try validateAccess()
                        guard unlinkIDs.isSubset(of: Set(activeLinkedTasks.map(\.id))) else {
                            throw GoalCyclePolicy.archiveStale
                        }
                        try goalStore.setGoalStatus(
                            goalID: goal.id,
                            status: targetStatus,
                            reason: reason,
                            unlinkTaskIDs: unlinkIDs,
                            expectedRevision: readout.key.goals
                        )
                        onDone("已将「\(goal.title)」标记为「\(targetStatus.label)」，原任务与项目未受影响。")
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
                .mistPrimaryAction()
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 480)
    }

    private var statusExplanation: String {
        switch targetStatus {
        case .paused:
            "暂停后将停止本周承诺新增推荐；恢复后继续沿用原周期时间线。"
        case .achieved:
            "标记提前达成后，可选择保留遗留任务关联或解除关联，系统不会取消任何任务或项目。"
        case .terminated:
            "终止投入仅停止本目标继续追踪，不会删除、取消或修改原计划中的任务和项目。"
        case .active:
            "恢复目标继续追踪。"
        }
    }
}
