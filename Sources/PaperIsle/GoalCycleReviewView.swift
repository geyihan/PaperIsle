import AppKit
import Charts
import SwiftUI
import IsleCore
import IslePlanning
import IsleStorage

/// Phase 5 Cycle Review & Delivery Dashboard (Section 12 / C07 / C08 / C09 / C10 / D05).
/// Renders:
/// - Section 12 summary metrics table (coverage, sum/sum execution, stage milestones, outcomes, effort)
/// - Four Apple `Charts` views with gaps preserved + clickable weeks + keyboard/VoiceOver table
/// - Drill-down into `GoalWeekReviewPanel` for any selected execution week
/// - Review note preview & two-step export with retryable link
/// - Archive action & next-cycle draft inheritance wizard.
struct GoalCycleReviewView: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let execWeeks: [GoalWeekWindow]
    @Binding var selectedWeekIndex: Int
    let openTask: (PlanItem) -> Void
    let openWeekGrid: (Date) -> Void
    let openDocument: (EntryKey) -> Void
    let onSelectCycle: (UUID) -> Void

    @UIState private var showExportSheet = false
    @UIState private var showInheritSheet = false
    @UIState private var showArchiveConfirm = false
    @UIState private var feedback: String?
    @UIState private var errorMessage: String?
    @UIState private var archiveRevision: UUID?
    @UIState private var loadedRequest: GoalReviewRequest?
    @UIState private var loadedSummary: GoalCycleExecutionAggregate?
    @UIState private var stageGroups: [StageGroup] = []
    @UIState private var outcomeSummaries: [UUID: GoalMetricEvaluation] = [:]
    @UIState private var originalSummaries: [UUID: GoalMetricEvaluation] = [:]

    private var cycleGoals: [GoalItem] {
        goalStore.goals(in: cycle.id)
    }

    private var request: GoalReviewRequest {
        GoalReviewRequest(cycleID: cycle.id, model: model, plans: planStore, store: goalStore)
    }

    private func refreshSummary(for input: GoalReviewRequest) async {
        loadedRequest = nil
        loadedSummary = nil
        stageGroups = []
        outcomeSummaries = [:]
        originalSummaries = [:]
        do {
            var options = GoalReviewPreviewOptions(from: nil)
            options.sections = [.timeGaps]
            let preview = try await input.makePreview(store: goalStore, plans: planStore, options: options)
            try Task.checkCancellation()
            guard request == input else { return }
            if !preview.hasRestrictedContent {
                let goals = cycleGoals
                let all = goalStore.observations
                let currentCycle = cycle
                let now = goalStore.clock()
                let worker = Task.detached(priority: .userInitiated) {
                    try GoalStageTrend.calculate(goals: goals, observations: all, cycle: currentCycle, now: now)
                }
                let details = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                    onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard request == input else { return }
                stageGroups = details.groups
                outcomeSummaries = details.primary
                originalSummaries = details.original
            }
            loadedSummary = preview.aggregate
            loadedRequest = input
        } catch {
            guard !Task.isCancelled, request == input else { return }
            loadedRequest = input
            errorMessage = error.localizedDescription
        }
    }

    private var selectedWindow: GoalWeekWindow? {
        execWeeks.first { $0.index == selectedWeekIndex } ?? execWeeks.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                headerActions
                if let feedback { Text(feedback).font(.caption).foregroundStyle(Ink.accent) }
                if let errorMessage { Text(errorMessage).font(.caption).foregroundStyle(.red) }

                if loadedRequest != request {
                    ProgressView("正在核对本周期…")
                } else if let agg = loadedSummary, !agg.hasRestrictedSuppression {
                    summaryCards(agg)
                    fourChartsGrid(agg)
                    accessibleWeeklyTable(agg)
                } else {
                    Label(GoalCyclePolicy.restrictedSummaryNotice, systemImage: "lock.shield")
                }

                if loadedRequest == request, loadedSummary?.hasRestrictedSuppression == false, let win = selectedWindow {
                    Divider()
                    GoalWeekReviewPanel(
                        model: model,
                        goalStore: goalStore,
                        planStore: planStore,
                        cycle: cycle,
                        weekWindow: win,
                        openTask: openTask,
                        openWeekGrid: openWeekGrid,
                        openDocument: openDocument
                    )
                }
            }
            .padding(PlannerLayout.margin)
        }
        .task(id: request) { await refreshSummary(for: request) }
        .sheet(isPresented: $showExportSheet) {
            GoalReviewExportSheet(
                model: model,
                goalStore: goalStore,
                planStore: planStore,
                cycle: cycle,
                openDocument: openDocument
            ) { msg in feedback = msg }
        }
        .sheet(isPresented: $showInheritSheet) {
            GoalInheritanceSheet(
                model: model,
                goalStore: goalStore,
                planStore: planStore,
                sourceCycle: cycle
            ) { created, skipped in
                let details = skipped.map { "\($0.title)（\($0.eligibility.label)）" }.joined(separator: "、")
                feedback = "已生成下期草稿「\(created.title)」。" + (details.isEmpty ? "" : "未带入 \(details)")
                onSelectCycle(created.id)
            }
        }
        .alert("确认归档周期「\(cycle.title)」？", isPresented: $showArchiveConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认归档") {
                do {
                    guard let archiveRevision else { throw GoalArchivePolicy.stale }
                    try goalStore.archiveCycle(cycle.id, expectedRevision: archiveRevision)
                    feedback = "周期已归档。历史记录保持只读可回看，可随时从归档创建下期草稿。"
                } catch { errorMessage = error.localizedDescription }
            }
        } message: {
            Text("归档后本周期结论与历史修订将保留只读，不会删除或修改任何计划任务与项目。")
        }
    }

    // MARK: - Header Actions

    private var headerActions: some View {
        HStack(spacing: MistLayout.gap) {
            VStack(alignment: .leading, spacing: 2) {
                Text("周期复盘与第 \(cycle.executionWeeks + cycle.reviewWeeks) 周验收 · \(cycle.title)")
                    .font(.headline)
                Text("固定执行区间（第 1–\(cycle.executionWeeks) 周）汇总，复盘周不计入执行分母。")
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            Spacer()
            if let existingKey = goalStore.reviewRecord(for: cycle.id)?.exportedNoteKey,
               model.materialEntry(existingKey.entryKey) != nil {
                Button("打开已存复盘笔记") { openDocument(existingKey.entryKey) }
            }
            Button("保存复盘笔记…") { showExportSheet = true }
            let status = cycle.effectiveStatus(at: goalStore.clock())
            if status == .archived || status == .pendingReview {
                Button("从归档创建下期草稿…") { showInheritSheet = true }
                    .mistPrimaryAction()
            }
            if status == .pendingReview {
                Button("归档周期") {
                    archiveRevision = goalStore.generation
                    showArchiveConfirm = true
                }
            }
        }
    }

    // MARK: - Section 12 Summary Metrics Table

    private func summaryCards(_ agg: GoalCycleExecutionAggregate) -> some View {
        let totalMinutes = agg.points.reduce(0) { $0 + $1.totalActualMinutes }
        let goalMinutes = agg.points.reduce(0) { sum, pt in
            sum + pt.goalActualMinutesByGoalID.values.reduce(0, +)
        }
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text("周期汇总").font(.subheadline.weight(.semibold))
            if agg.hasRestrictedSuppression {
                Label(GoalCyclePolicy.restrictedSummaryNotice, systemImage: "lock.shield")
                    .font(.callout).foregroundStyle(PlanCalendarLayout.amber)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                summaryRow(
                    label: "覆盖范围",
                    value: "已结算 \(agg.settledWeekCount) 周，未确认 \(agg.unconfirmedWeekCount) 周，待核对 \(agg.pendingVerificationWeekCount) 周" + (agg.restrictedWeekCount > 0 ? "，受限 \(agg.restrictedWeekCount) 周" : ""),
                    note: "缺周单独列出，不用 0 代替"
                )
                summaryRow(
                    label: "行动执行",
                    value: agg.hasRestrictedSuppression ? "无法完整核对" : "\(agg.totalFulfilled)/\(agg.totalCommitted)（\(agg.aggregateRateText)）",
                    note: "已结算周分子之和除以分母之和，不平均各周比例"
                )
                summaryRow(
                    label: "投入与干扰",
                    value: agg.hasRestrictedSuppression ? "受限不输出" : "总计 \(formatHours(totalMinutes))，目标相关 \(formatHours(goalMinutes))",
                    note: "按主归属去重，临时工作与目标相关不重复相加"
                )
            }
            if !agg.hasRestrictedSuppression {
                Divider()
                ForEach(cycleGoals) { goal in
                    let eval = outcomeSummaries[goal.id]
                    HStack {
                        Text(verbatim: goal.title).font(.callout.weight(.medium))
                        Spacer()
                        Text(eval?.primaryDisplay ?? GoalCyclePolicy.unrecordedMark)
                            .font(.callout.monospacedDigit())
                        if let orig = originalSummaries[goal.id] {
                            Text("（原口径 \(orig.primaryDisplay)）").font(.caption).foregroundStyle(Ink.secondary)
                        }
                    }
                }
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func summaryRow(label: String, value: String, note: String) -> some View {
        GridRow {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
            Text(value).font(.callout.weight(.medium)).monospacedDigit()
            Text(note).font(.caption2).foregroundStyle(Ink.secondary)
        }
    }

    // MARK: - Four Charts (Section 12, Apple Charts, gaps left empty)

    private func fourChartsGrid(_ agg: GoalCycleExecutionAggregate) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("四个周期复盘视图（缺记录周留空；点击任一周或下方表格查看该周依据）")
                .font(.subheadline.weight(.semibold))
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: MistLayout.interval) {
                executionChartCard(agg)
                stageOutcomeChartCard
                effortByGoalChartCard(agg)
                interferenceChartCard(agg)
            }
        }
    }

    /// Chart 1: Weekly commitment fulfillment & denominator (optional 85% reference line)
    private func executionChartCard(_ agg: GoalCycleExecutionAggregate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("1. 各周承诺兑现率与分母").font(.caption.weight(.semibold))
            if agg.hasRestrictedSuppression {
                Text(GoalCyclePolicy.restrictedSummaryNotice).font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                    .frame(height: 140)
            } else {
                Chart {
                    ForEach(agg.points) { pt in
                        if let rate = pt.ratePercent, pt.coverage == .settled || pt.coverage == .provisional {
                            BarMark(
                                x: .value("周次", "W\(pt.weekIndex)"),
                                y: .value("兑现率%", rate)
                            )
                            .foregroundStyle(pt.weekIndex == selectedWeekIndex ? Color.accentColor : Color.accentColor.opacity(0.45))
                            .annotation(position: .top) {
                                Text("\(pt.fulfilled ?? 0)/\(pt.total ?? 0)")
                                    .font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
                            }
                        }
                    }
                    if let ref = cycle.referenceExecutionPercent {
                        RuleMark(y: .value("参考线", ref))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                            .foregroundStyle(PlanCalendarLayout.amber)
                    }
                }
                .chartYScale(domain: 0...100)
                .frame(height: 140)
                .accessibilityLabel("各周承诺兑现率柱状图，缺记录周留空")
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    /// Chart 2: Stage expected vs actual outcomes at milestone weeks
    private var stageOutcomeChartCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("2. 阶段预期与实际成果").font(.caption.weight(.semibold))
            if stageGroups.isEmpty {
                Text("暂无阶段记录").font(.caption2).foregroundStyle(Ink.secondary)
                    .frame(height: 140, alignment: .center)
            } else {
                ForEach(stageGroups) { group in
                    Text(verbatim: group.title).font(.caption)
                    Chart(group.points) { point in
                        BarMark(x: .value("节点", point.week), y: .value("数值", point.value))
                            .position(by: .value("口径", point.series))
                            .foregroundStyle(by: .value("口径", point.series))
                    }
                    .frame(height: 140)
                    .accessibilityLabel("阶段预期与实际成果对照图，\(group.title)")
                }
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    /// Chart 3: Actual effort attributed by primary goal
    private struct EffortPoint: Identifiable {
        let id = UUID()
        let weekLabel: String
        let goalTitle: String
        let minutes: Int
    }

    private func effortByGoalChartCard(_ agg: GoalCycleExecutionAggregate) -> some View {
        let titlesByID = Dictionary(uniqueKeysWithValues: cycleGoals.map { ($0.id, $0.title) })
        var rows = [EffortPoint]()
        for pt in agg.points {
            for (gid, mins) in pt.goalActualMinutesByGoalID where mins > 0 {
                rows.append(EffortPoint(weekLabel: "W\(pt.weekIndex)", goalTitle: titlesByID[gid] ?? "目标", minutes: mins))
            }
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text("3. 按主要目标归集的实际时间（分钟）").font(.caption.weight(.semibold))
            if agg.hasRestrictedSuppression {
                Text(GoalCyclePolicy.restrictedSummaryNotice).font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                    .frame(height: 140)
            } else if rows.isEmpty {
                Text("暂无目标关联的已计时记录（缺记录处留空）").font(.caption2).foregroundStyle(Ink.secondary)
                    .frame(height: 140, alignment: .center)
            } else {
                Chart(rows) { row in
                    BarMark(
                        x: .value("周次", row.weekLabel),
                        y: .value("分钟", row.minutes)
                    )
                    .foregroundStyle(by: .value("目标", row.goalTitle))
                }
                .frame(height: 140)
                .accessibilityLabel("按主要目标归集的实际时间柱状图")
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    /// Chart 4: Extra/temporary completions & per-week reschedule events
    private struct InterferencePoint: Identifiable {
        let id = UUID()
        let weekLabel: String
        let category: String
        let count: Int
    }

    private func interferenceChartCard(_ agg: GoalCycleExecutionAggregate) -> some View {
        var rows = [InterferencePoint]()
        for pt in agg.points {
            if pt.extraCompletedCount > 0 {
                rows.append(InterferencePoint(weekLabel: "W\(pt.weekIndex)", category: "临时完成", count: pt.extraCompletedCount))
            }
            if let moves = pt.moveEventCount, moves > 0 {
                rows.append(InterferencePoint(weekLabel: "W\(pt.weekIndex)", category: "当周改期事件", count: moves))
            }
        }
        let allExact = agg.points.allSatisfy(\.moveCountExact)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("4. 临时工作与当周改期事件").font(.caption.weight(.semibold))
                Spacer()
                if !allExact {
                    Text("含累计值，无法还原单周改期").font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                }
            }
            if rows.isEmpty {
                Text("暂无临时完成或改期事件记录").font(.caption2).foregroundStyle(Ink.secondary)
                    .frame(height: 140, alignment: .center)
            } else {
                Chart(rows) { row in
                    BarMark(
                        x: .value("周次", row.weekLabel),
                        y: .value("事件数", row.count)
                    )
                    .position(by: .value("类型", row.category))
                    .foregroundStyle(by: .value("类型", row.category))
                }
                .frame(height: 140)
                .accessibilityLabel("临时工作与当周改期事件图")
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    // MARK: - Companion Keyboard & VoiceOver Accessible Table (Section 12 / C10)

    private func accessibleWeeklyTable(_ agg: GoalCycleExecutionAggregate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("逐周明细表（键盘与辅助功能可访问，点击行查看该周详细依据）").font(.subheadline.weight(.semibold))
            ForEach(agg.points) { pt in
                let isSelected = pt.weekIndex == selectedWeekIndex
                Button {
                    selectedWeekIndex = pt.weekIndex
                } label: {
                    HStack(spacing: MistLayout.interval) {
                        Text("第 \(pt.weekIndex) 周").font(.caption.weight(.semibold)).frame(width: 56, alignment: .leading)
                        Text(pt.weekKey).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary).frame(width: 84, alignment: .leading)
                        Text(coverageText(pt)).font(.caption.monospacedDigit()).frame(width: 110, alignment: .leading)
                        Text("总工时 \(pt.totalActualMinutes)m").font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                        Text("临时 \(pt.extraCompletedCount)").font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                        Text(pt.moveCountExact ? "改期 \(pt.moveEventCount ?? 0)" : "改期无法还原")
                            .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                        Spacer()
                        if isSelected {
                            Text("当前选中").font(.caption2).foregroundStyle(Ink.accent)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(isSelected ? Ink.accent.opacity(0.14) : Ink.paper, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("第 \(pt.weekIndex) 周，起始 \(pt.weekKey)，\(coverageText(pt))，总工时 \(pt.totalActualMinutes) 分钟，临时完成 \(pt.extraCompletedCount) 项")
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func coverageText(_ pt: GoalCycleWeekPoint) -> String {
        switch pt.coverage {
        case .settled: "已结算 \(pt.fulfilled ?? 0)/\(pt.total ?? 0)"
        case .provisional: "暂计 \(pt.fulfilled ?? 0)/\(pt.total ?? 0)"
        case .unconfirmed: "未确认（—）"
        case .pendingVerification: "待核对"
        case .restricted: "权限受限"
        }
    }

    private func formatHours(_ minutes: Int) -> String {
        let h = Double(minutes) / 60.0
        if minutes % 60 == 0 { return "\(minutes / 60) 小时" }
        return "\(GoalMetricFormat.number(h)) 小时"
    }
}

// MARK: - Review Markdown Note Preview & Export Sheet (Section 12 & 14 / C09 / D05)

struct GoalReviewExportSheet: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let openDocument: (EntryKey) -> Void
    let onFinished: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var options: GoalReviewPreviewOptions
    @UIState private var selectedLibraryID: UUID?
    @UIState private var preview: GoalReviewPreview?
    @UIState private var pending: GoalReviewDelivery?
    @UIState private var buildID: UUID? = UUID()
    @UIState private var verifying = false
    @UIState private var notice: String?
    @UIState private var error: String?
    @UIState private var busy = false

    private var request: GoalReviewRequest {
        let target = model.writable.first { $0.id == selectedLibraryID }
        return GoalReviewRequest(cycleID: cycle.id, model: model, plans: planStore, store: goalStore, target: target)
    }

    private var checkedPreview: GoalReviewPreview? {
        guard let preview, preview.options == options, preview.cycleID == cycle.id,
              preview.stamp == request.stamp, preview.stamp.targetLibraryID == selectedLibraryID,
              planStore.issue == nil, goalStore.issue == nil else { return nil }
        return preview
    }

    private var canSave: Bool {
        !busy && !verifying && !model.inProgress && pending == nil && checkedPreview?.hasRestrictedContent == false &&
        selectedLibraryID != nil && goalStore.reviewRecord(for: cycle.id)?.exportedNoteKey == nil
    }

    init(
        model: Workspace,
        goalStore: GoalStore,
        planStore: PlanStore,
        cycle: GoalCycle,
        openDocument: @escaping (EntryKey) -> Void,
        onFinished: @escaping (String) -> Void
    ) {
        self.model = model
        self.goalStore = goalStore
        self.planStore = planStore
        self.cycle = cycle
        self.openDocument = openDocument
        self.onFinished = onFinished
        _options = State(initialValue: GoalReviewPreviewOptions(from: goalStore.reviewRecord(for: cycle.id)))
        _selectedLibraryID = State(initialValue: model.writable.first?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text("保存周期复盘笔记 · 预览与核对").font(.title3.weight(.semibold))
                Spacer()
                Button("刷新预览") { preview = nil; buildID = UUID() }.disabled(busy || verifying)
            }

            HStack(alignment: .top, spacing: MistLayout.interval) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("选择导出章节").font(.caption.weight(.semibold))
                    ForEach(GoalReviewExportSection.allCases) { sec in
                        Toggle(sec.label, isOn: Binding(
                            get: { options.sections.contains(sec) },
                            set: { on in
                                if on { if !options.sections.contains(sec) { options.sections.append(sec) } }
                                else { options.sections.removeAll { $0 == sec } }
                            }
                        ))
                        .font(.caption)
                    }
                    Divider()
                    Toggle("包含任务标题（默认仅汇总计数）", isOn: $options.includeTaskTitles)
                        .font(.caption)
                    Toggle("包含关联资料引用", isOn: $options.includeMaterialReferences)
                        .font(.caption)
                    Toggle("包含私密动机与取舍（默认不导出）", isOn: $options.includePrivateMotivation)
                        .font(.caption)

                    Divider()
                    Text("目标知识库").font(.caption.weight(.semibold))
                    Picker("目标知识库", selection: $selectedLibraryID) {
                        ForEach(model.writable) { shelf in
                            Text(shelf.displayName).tag(UUID?.some(shelf.id))
                        }
                    }
                    .labelsHidden()


                    TextField("遗留决定", text: $options.summaryText, axis: .vertical).lineLimit(2...3)
                        .textFieldStyle(.roundedBorder).font(.caption)
                    TextField("经验总结", text: $options.lessonsText, axis: .vertical).lineLimit(2...3)
                        .textFieldStyle(.roundedBorder).font(.caption)
                    TextField("下一轮重点", text: $options.nextFocusText, axis: .vertical).lineLimit(2...3)
                        .textFieldStyle(.roundedBorder).font(.caption)
                }
                .frame(width: 240)
                .disabled(busy || pending != nil)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Markdown 预览").font(.caption.weight(.semibold))
                    if let preview = checkedPreview {
                        Text(preview.targetLibraryNotice).font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                        ScrollView {
                            Text(verbatim: preview.markdown)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.disabled)
                        }
                        .padding(8)
                        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    } else {
                        Text(buildID == nil ? "内容或范围变更后请刷新预览，核对后再输出。" : "正在核对本次预览…").font(.caption).foregroundStyle(Ink.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let notice { Text(notice).font(.caption).foregroundStyle(Ink.accent) }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }

            HStack {
                if let pending {
                    Button("核对已有笔记并补关联") { recover(pending) }
                        .mistPrimaryAction().disabled(busy || model.inProgress)
                } else if let key = goalStore.reviewRecord(for: cycle.id)?.exportedNoteKey,
                          model.materialEntry(key.entryKey) != nil {
                    Button("打开已存笔记") { openDocument(key.entryKey); dismiss() }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button("复制摘要") { copyPreview() }
                    .disabled(busy || checkedPreview?.hasRestrictedContent != false)
                Button("保存为普通 Markdown 笔记") { saveNote() }
                    .mistPrimaryAction()
                    .disabled(!canSave)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 780, height: 560)
        .interactiveDismissDisabled(busy)
        .onAppear { readPending() }
        .onChange(of: options) { _, _ in invalidate() }
        .onChange(of: request) { _, _ in invalidate() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in invalidate() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in invalidate() }
        .task(id: buildID) {
            guard let id = buildID else { return }
            await rebuildPreview(id: id)
        }
        .task(id: preview?.id) {
            guard preview != nil else { return }
            do { try await MaterialReviewStamp(model, customer: nil).monitorAccess(model.files) }
            catch { if !Task.isCancelled, !busy { invalidate() } }
        }
        .task(id: preview?.id) {
            guard let preview else { return }
            do { try await planStore.monitorRevision(preview.stamp.planGeneration) }
            catch { if !Task.isCancelled, !busy { invalidate() } }
        }
        .task(id: preview?.id) {
            guard let preview else { return }
            do {
                try await LocalArchiveFile<GoalArchivePolicy>.monitor(home: goalStore.home, allowMissing: false) {
                    guard try goalStore.archive.read().revisionID == preview.stamp.goalGeneration else {
                        throw GoalReviewExportError.scopeChanged
                    }
                }
            } catch { if !Task.isCancelled, !busy { invalidate() } }
        }
    }

    private func invalidate() {
        preview = nil
        buildID = nil
        notice = nil
    }

    private func readPending() {
        do {
            pending = try GoalReviewDelivery.read(cycleID: cycle.id, home: goalStore.home)
            if let pending {
                if goalStore.reviewRecord(for: cycle.id)?.exportedNoteKey == GoalDocumentRef(pending.key) {
                    try pending.finish(home: goalStore.home)
                    self.pending = nil
                } else {
                    notice = "上次写入尚未核对。请连接原知识库，核对笔记后仅补关联。"
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func rebuildPreview(id: UUID) async {
        let input = request
        let values = options
        error = nil
        verifying = true
        defer { if buildID == id || buildID == nil { verifying = false } }
        do {
            let result = try await input.makePreview(store: goalStore, plans: planStore, options: values)
            guard !Task.isCancelled, id == buildID, input == request, values == options else { return }
            preview = result
            buildID = nil
        } catch {
            guard !Task.isCancelled, id == buildID else { return }
            self.error = error.localizedDescription
            invalidate()
        }
    }

    private func copyPreview() {
        guard let preview = checkedPreview else { return }
        do {
            try GoalReviewMarkdownBuilder.validateBeforeOutput(
                preview: preview, currentWorkScope: planStore.preferences.workScope,
                currentOmniEnabled: model.omniEnabled, currentMountedLibraryIDs: Set(model.shelves.map(\.id)),
                currentPlanGeneration: planStore.generation, currentGoalGeneration: goalStore.generation
            )
            try planStore.checkRevision(preview.stamp.planGeneration)
            guard try goalStore.archive.read().revisionID == preview.stamp.goalGeneration else {
                throw GoalReviewExportError.scopeChanged
            }
            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
            let pb = NSPasteboard.general
            pb.clearContents()
            guard pb.setString(preview.markdown, forType: .string) else { throw Problem("无法写入剪贴板。") }
            notice = "已复制核对过的复盘预览。"
        } catch {
            self.error = error.localizedDescription
            invalidate()
        }
    }

    private func saveNote() {
        guard canSave, let shown = checkedPreview, let libraryID = selectedLibraryID else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                guard checkedPreview?.id == shown.id else { throw GoalReviewExportError.scopeChanged }
                let result = try await GoalReviewNoteExporter.exportViaWorkspace(
                    preview: shown, targetLibraryID: libraryID, workspace: model,
                    goalStore: goalStore, planStore: planStore
                )
                if result.needsLinkRetry {
                    readPending()
                    self.error = result.errorMessage
                } else {
                    onFinished("已保存周期复盘笔记，可在知识库中独立编辑。")
                    dismiss()
                }
            } catch {
                invalidate()
                self.error = error.localizedDescription
                readPending()
            }
        }
    }

    /// A callback can fail after the ordinary document was committed. Reopen the same
    /// library and check the reserved document ID before either relinking or unlocking.
    private func recover(_ delivery: GoalReviewDelivery) {
        guard !busy, !model.inProgress,
              let target = model.writable.first(where: { $0.id == delivery.key.library }) else {
            error = GoalReviewExportError.libraryUnavailable.localizedDescription
            return
        }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let library = try await Task.detached(priority: .userInitiated) {
                    try LibraryStore.load(at: target.library.root)
                }.value
                guard !model.inProgress, library.id == target.id,
                      let current = model.writable.first(where: { $0.id == target.id }),
                      current.library.root == target.library.root,
                      current.library.revision == library.revision else { throw GoalReviewExportError.scopeChanged }
                if let note = library.documents.first(where: { $0.id == delivery.key.document }) {
                    _ = try GoalReviewNoteExporter.retryAttachNote(
                        receipt: delivery.receipt(title: note.title, linked: false),
                        cycleID: cycle.id, goalStore: goalStore
                    )
                    onFinished("已关联原笔记。")
                    dismiss()
                } else {
                    try delivery.finish(home: goalStore.home)
                    pending = nil
                    invalidate()
                    notice = "原知识库未找到上次写入的笔记，请刷新预览后再保存。"
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct StageGroup: Identifiable, Sendable {
    struct Point: Identifiable, Sendable {
        let id = UUID()
        let week: String
        let series: String
        let value: Double
    }
    let id = UUID()
    let title: String
    let points: [Point]
}

private struct GoalStageTrend: Sendable {
    var groups: [StageGroup] = []
    var primary: [UUID: GoalMetricEvaluation] = [:]
    var original: [UUID: GoalMetricEvaluation] = [:]

    static func calculate(goals: [GoalItem], observations: [GoalObservation], cycle: GoalCycle,
                          now: Date) throws -> Self {
        var result = Self()
        let byGoal = Dictionary(grouping: observations, by: \.goalID)
        let windows = try GoalCycleCalendar.windows(for: cycle)
        for goal in goals {
            try Task.checkCancellation()
            let records = byGoal[goal.id] ?? []
            let current = try GoalMetricEngine.evaluate(goal: goal, observations: records, cycle: cycle,
                                                         currentWeekIndex: cycle.executionWeeks, now: now)
            result.primary[goal.id] = current.primary
            result.original[goal.id] = current.originalPrimary
            var byUnit = [String: [StageGroup.Point]]()
            for ms in goal.milestones.sorted(by: { $0.weekIndex < $1.weekIndex }) {
                try Task.checkCancellation()
                guard let window = windows.first(where: { $0.index == ms.weekIndex }),
                      window.start < (cycle.endedEarlyAt ?? .distantFuture) else { continue }
                let metric = try GoalMetricEngine.evaluate(goal: goal, observations: records, cycle: cycle,
                                                           currentWeekIndex: ms.weekIndex, now: now).primary
                let label = "第 \(ms.weekIndex) 周 · \(ms.title)"
                if let expected = ms.expectedValue, expected.isFinite {
                    byUnit[goal.originalPrimaryMetric.unit, default: []].append(.init(week: label, series: "预期", value: expected))
                }
                if window.start <= now, let actual = metric.rawValue, actual.isFinite,
                   metric.latestObservationAt != nil {
                    byUnit[metric.unit, default: []].append(.init(week: label, series: "实际", value: actual))
                }
            }
            for unit in byUnit.keys.sorted() {
                result.groups.append(StageGroup(title: unit.isEmpty ? goal.title : "\(goal.title) · \(unit)",
                                                points: byUnit[unit] ?? []))
            }
        }
        return result
    }
}
