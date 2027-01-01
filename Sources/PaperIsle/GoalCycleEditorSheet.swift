import SwiftUI
import IsleCore
import IslePlanning

/// Form for creating or editing a goal cycle draft or updating an active cycle.
/// Enforces field-level validation (A03) and explicit overlap protection (A04).
struct GoalCycleEditorSheet: View {
    @ObservedObject var goalStore: GoalStore
    let existing: GoalCycle?
    let onSaved: (GoalCycle) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var baseRevision: UUID
    @UIState private var zone: TimeZone
    @UIState private var dirty = false
    @UIState private var confirmDiscard = false
    @UIState private var confirmShorten = false
    @UIState private var title: String
    @UIState private var theme: String
    @UIState private var startDate: Date
    @UIState private var executionWeeksText: String
    @UIState private var visionSummary: String
    @UIState private var weeklyBudgetHoursText: String
    @UIState private var excludedTimeNote: String
    @UIState private var primaryRiskNote: String
    @UIState private var useReferenceLine: Bool
    @UIState private var errorField: String?
    @UIState private var errorMessage: String?

    init(goalStore: GoalStore, existing: GoalCycle? = nil, onSaved: @escaping (GoalCycle) -> Void) {
        self.goalStore = goalStore
        self.existing = existing
        self.onSaved = onSaved
        let zone = existing.flatMap { TimeZone(identifier: $0.timeZoneID) } ?? .current
        let initialDate = existing.flatMap { try? GoalCycleCalendar.decodeMonday($0.startWeekKey, in: zone) } ?? .now
        _baseRevision = State(initialValue: goalStore.generation)
        _zone = State(initialValue: zone)
        _title = State(initialValue: existing?.title ?? "")
        _theme = State(initialValue: existing?.theme ?? "")
        _startDate = State(initialValue: initialDate)
        _executionWeeksText = State(initialValue: String(existing?.executionWeeks ?? GoalCyclePolicy.defaultExecutionWeeks))
        _visionSummary = State(initialValue: existing?.visionSummary ?? "")
        if let mins = existing?.resourceAssumptions.weeklyBudgetMinutes {
            _weeklyBudgetHoursText = State(initialValue: Self.hourText(for: mins))
        } else {
            _weeklyBudgetHoursText = State(initialValue: "")
        }
        _excludedTimeNote = State(initialValue: existing?.resourceAssumptions.excludedTimeNote ?? "")
        _primaryRiskNote = State(initialValue: existing?.resourceAssumptions.primaryRiskNote ?? "")
        _useReferenceLine = State(initialValue: existing?.referenceExecutionPercent != nil)
    }

    private static func hourText(for minutes: Int) -> String {
        if minutes.isMultiple(of: PlanClock.minutesPerHour) {
            return String(minutes / PlanClock.minutesPerHour)
        }
        return String(Double(minutes) / Double(PlanClock.minutesPerHour))
    }

    /// Validate the bounds before converting hours to minutes, including old fractional budgets.
    nonisolated static func budgetMinutes(for text: String) throws -> Int? {
        let input = text.clean
        guard !input.isEmpty else { return nil }
        let allowed = GoalCyclePolicy.weeklyBudgetMinutesRange
        let upper = allowed.upperBound / PlanClock.minutesPerHour
        guard let hours = Double(input), hours.isFinite, hours > .zero, hours <= Double(upper) else {
            throw GoalCyclePolicy.ValidationError(field: "每周可投入量", message: "请填写正数，每周最多 \(upper) 小时。")
        }
        let minutes = hours * Double(PlanClock.minutesPerHour)
        guard abs(minutes - minutes.rounded()) <= minutes.ulp,
              let count = Int(exactly: minutes.rounded()), allowed.contains(count) else {
            throw GoalCyclePolicy.ValidationError(field: "每周可投入量", message: "请填写能换算为整分钟的小时数。")
        }
        return count
    }

    private var editedFields: [String] {
        [title, theme, String(startDate.timeIntervalSinceReferenceDate), executionWeeksText, visionSummary,
         weeklyBudgetHoursText, excludedTimeNote, primaryRiskNote, String(useReferenceLine)]
    }

    private var previewDates: String {
        guard let weeks = Int(executionWeeksText.clean),
              GoalCyclePolicy.executionWeeksRange.contains(weeks),
              let mondayKey = try? GoalCycleCalendar.mondayKey(containing: startDate, in: zone) else {
            return "请检查开始周与执行周数"
        }
        let temp = GoalCycle(title: "预览", timeZoneID: zone.identifier,
                             startWeekKey: mondayKey, executionWeeks: weeks,
                             reviewWeeks: existing?.reviewWeeks ?? GoalCyclePolicy.defaultReviewWeeks)
        guard let bounds = try? GoalCycleCalendar.executionBounds(for: temp) else {
            return "日期超出有效范围"
        }
        let startText = GoalCycleCalendar.formatDayKey(bounds.start, in: zone)
        let endText = GoalCycleCalendar.formatDayKey(bounds.lastDay, in: zone)
        let revStart = GoalCycleCalendar.formatDayKey(bounds.reviewStart, in: zone)
        let revEnd = bounds.reviewLastDay.map { GoalCycleCalendar.formatDayKey($0, in: zone) } ?? revStart
        return "周一折算：\(startText) 至 \(endText)（\(weeks) 周执行） · 复盘周：\(revStart) 至 \(revEnd)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            HStack {
                Label(existing == nil ? "创建目标周期" : "编辑周期信息", systemImage: GoalsUI.icon)
                    .font(.title3.weight(.semibold))
                Spacer()
                Text(zone.identifier).font(.caption).foregroundStyle(Ink.secondary)
            }
            .padding(PlannerLayout.margin)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    fieldRow("周期名称*", isHighlighted: errorField == "周期名称") {
                        TextField("例如：技术积累 · 2027 Q1", text: $title)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("周期名称")
                    }
                    fieldRow("主题（可选）", isHighlighted: errorField == "周期主题") {
                        TextField("聚焦的核心方向", text: $theme)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack(spacing: MistLayout.interval) {
                        fieldRow("开始周*", isHighlighted: errorField == "开始周") {
                            DatePicker("", selection: $startDate, displayedComponents: .date)
                                .labelsHidden().environment(\.timeZone, zone)
                                .disabled(existing != nil && existing?.status != .draft)
                        }
                        fieldRow("执行周数*", isHighlighted: errorField == "执行周数") {
                            TextField(String(GoalCyclePolicy.defaultExecutionWeeks), text: $executionWeeksText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                                .disabled(existing != nil && existing?.status != .draft)
                        }
                    }
                    Text(previewDates)
                        .font(.caption)
                        .foregroundStyle(Ink.secondary)
                        .padding(MistLayout.gap)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))

                    DisclosureGroup("愿景、长期方向与资源假设（可稍后补充）") {
                        VStack(alignment: .leading, spacing: MistLayout.gap) {
                            fieldRow("愿景与长期方向", isHighlighted: errorField == "愿景与长期方向") {
                                TextField("为什么做这一轮周期？不强制写入知识库", text: $visionSummary, axis: .vertical)
                                    .lineLimit(2...4)
                                    .textFieldStyle(.roundedBorder)
                            }
                            fieldRow("每周可投入小时（可选）", isHighlighted: errorField == "每周可投入量") {
                                TextField("例如：24（仅作容量对比，实际以日历核对为准）", text: $weeklyBudgetHoursText)
                                    .textFieldStyle(.roundedBorder)
                            }
                            fieldRow("排除时间（可选）", isHighlighted: errorField == "排除时间") {
                                TextField("例如：出差周、固定会议时段", text: $excludedTimeNote)
                                    .textFieldStyle(.roundedBorder)
                            }
                            fieldRow("主要风险（可选）", isHighlighted: errorField == "主要风险") {
                                TextField("可能打断推进的外部依赖或风险", text: $primaryRiskNote)
                                    .textFieldStyle(.roundedBorder)
                            }
                            Toggle("显示 \(GoalMetricFormat.number(existing?.referenceExecutionPercent ?? GoalCyclePolicy.optionalExecutionReferencePercent))% 执行率参考线", isOn: $useReferenceLine)
                        }
                        .padding(.top, MistLayout.gap)
                    }

                    if let errorMessage {
                        HStack(alignment: .top, spacing: MistLayout.gap) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                            VStack(alignment: .leading, spacing: 2) {
                                if let errorField {
                                    Text("字段错误：\(errorField)").font(.callout.weight(.semibold)).foregroundStyle(.red)
                                }
                                Text(errorMessage).font(.callout).foregroundStyle(.red)
                            }
                        }
                        .padding(MistLayout.gap)
                        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    }
                }
                .padding(PlannerLayout.margin)
            }
            .background(Ink.paper)

            Divider()
            HStack {
                Text("草稿可多份；启用前至少需包含一个有效目标与验收条件。")
                    .font(.caption).foregroundStyle(Ink.secondary)
                Spacer()
                Button("取消") {
                    if dirty { confirmDiscard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button(existing == nil ? "保存草稿" : "保存修改") { save() }
                    .mistPrimaryAction()
                    .keyboardShortcut(.defaultAction)
            }
            .padding(PlannerLayout.margin)
        }
        .frame(width: 560, height: 500)
        .mistSheet().foregroundStyle(Ink.primary)
        .interactiveDismissDisabled(dirty)
        .onChange(of: editedFields) { _, _ in dirty = true }
        .alert("离开周期编辑？", isPresented: $confirmDiscard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃修改", role: .destructive) { dismiss() }
        }
        .alert("缩短执行周期？", isPresented: $confirmShorten) {
            Button("继续编辑", role: .cancel) {}
            Button("确认缩短") { save(allowShortening: true) }
        } message: {
            Text("超出范围的截止周、里程碑、检查周和候选行动将移至第 \(executionWeeksText.clean) 周，重复的检查周将合并。")
        }
    }

    private func fieldRow<Content: View>(_ label: String, isHighlighted: Bool, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(isHighlighted ? .red : Ink.secondary)
            content()
        }
    }

    private func save(allowShortening: Bool = false) {
        errorField = nil
        errorMessage = nil
        do {
            guard goalStore.generation == baseRevision else { throw GoalCyclePolicy.archiveStale }
            guard existing != nil || zone == .current else {
                throw GoalCyclePolicy.ValidationError(field: "开始周", message: "设备时区已改变，请重新打开周期编辑器。")
            }
            let range = GoalCyclePolicy.executionWeeksRange
            guard let weeks = Int(executionWeeksText.clean), range.contains(weeks) else {
                throw GoalCyclePolicy.ValidationError(field: "执行周数", message: "请输入 \(range.lowerBound) 至 \(range.upperBound) 之间的整数。")
            }
            let budgetMinutes = try Self.budgetMinutes(for: weeklyBudgetHoursText)
            if let existing, existing.status == .draft, weeks < existing.executionWeeks, !allowShortening {
                confirmShorten = true
                return
            }
            let assumptions = GoalResourceAssumptions(
                weeklyBudgetMinutes: budgetMinutes,
                excludedTimeNote: excludedTimeNote,
                primaryRiskNote: primaryRiskNote
            )
            let refLine = useReferenceLine ? (existing?.referenceExecutionPercent ?? GoalCyclePolicy.optionalExecutionReferencePercent) : nil
            if var updated = existing {
                updated.title = try GoalCyclePolicy.validateSingleLine(title, field: "周期名称", limit: GoalCyclePolicy.maxTitle, allowEmpty: false)
                updated.theme = try GoalCyclePolicy.validateSingleLine(theme, field: "周期主题", limit: GoalCyclePolicy.maxTheme, allowEmpty: true)
                if updated.status == .draft {
                    let zone = try GoalCyclePolicy.validateTimeZone(updated.timeZoneID)
                    updated.startWeekKey = try GoalCycleCalendar.mondayKey(containing: startDate, in: zone)
                    updated.executionWeeks = weeks
                }
                updated.visionSummary = visionSummary
                updated.resourceAssumptions = assumptions
                updated.referenceExecutionPercent = refLine
                try goalStore.updateCycle(updated, expectedRevision: baseRevision)
                onSaved(goalStore.cycles.first { $0.id == updated.id } ?? updated)
            } else {
                let created = try goalStore.createCycleDraft(
                    title: title,
                    theme: theme,
                    startDate: startDate,
                    executionWeeks: weeks,
                    timeZone: zone,
                    visionSummary: visionSummary,
                    resourceAssumptions: assumptions,
                    referenceExecutionPercent: refLine
                )
                onSaved(created)
            }
            dismiss()
        } catch let err as GoalCyclePolicy.ValidationError {
            errorField = err.field
            errorMessage = err.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct GoalCycleEarlyEndSheet: View {
    @ObservedObject var goalStore: GoalStore
    let cycle: GoalCycle
    @Environment(\.dismiss) private var dismiss
    @UIState private var baseRevision: UUID?
    @UIState private var reason = ""
    @UIState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Label("提前结束周期 · \(cycle.title)", systemImage: "flag.checkered")
                .font(.headline)
            Text("提前结束会保留原因与实际截止时刻，并将周期转为「待复盘」，不删除已发生的投入与历史承诺。")
                .font(.callout).foregroundStyle(Ink.secondary)
            TextField("请输入提前结束原因（必填）", text: $reason)
                .textFieldStyle(.roundedBorder)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认提前结束") {
                    do {
                        guard let baseRevision else { throw GoalCyclePolicy.archiveStale }
                        try goalStore.endCycleEarly(cycle.id, reason: reason, expectedRevision: baseRevision)
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .mistPrimaryAction()
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 440)
        .onAppear { if baseRevision == nil { baseRevision = goalStore.generation } }
        .mistSheet().foregroundStyle(Ink.primary)
    }
}
