import SwiftUI
import IsleCore
import IslePlanning

// MARK: - Goal Editor Sheet (Section 04)

struct GoalEditorSheet: View {
    @ObservedObject var goalStore: GoalStore
    let cycle: GoalCycle
    let existing: GoalItem?
    let onSaved: (GoalItem) -> Void
    @Environment(\.dismiss) private var dismiss

    @UIState private var baseRevision: UUID
    @UIState private var title: String
    @UIState private var expectedOutcome: String
    @UIState private var acceptanceCriteria: String
    @UIState private var targetWeek: Int
    @UIState private var metricName: String
    @UIState private var metricKind: GoalMetricKind
    @UIState private var metricUnit: String
    @UIState private var targetCountText: String
    @UIState private var startValueText: String
    @UIState private var targetValueText: String
    @UIState private var weeklyTargetText: String
    @UIState private var requiresEvidence: Bool

    // Collapsible secondary fields
    @UIState private var domain: String
    @UIState private var descriptionText: String
    @UIState private var motivation: String
    @UIState private var willingInvestment: String
    @UIState private var tradeoffs: String
    @UIState private var dependenciesNote: String
    @UIState private var blockerNote: String
    @UIState private var contingencyNote: String

    @UIState private var dirty = false
    @UIState private var confirmDiscard = false
    @UIState private var errorField: String?
    @UIState private var errorMessage: String?

    init(goalStore: GoalStore, cycle: GoalCycle, existing: GoalItem? = nil, onSaved: @escaping (GoalItem) -> Void) {
        self.goalStore = goalStore
        self.cycle = cycle
        self.existing = existing
        self.onSaved = onSaved
        _baseRevision = State(initialValue: goalStore.generation)
        let m = existing?.primaryMetric
        _title = State(initialValue: existing?.title ?? "")
        _expectedOutcome = State(initialValue: existing?.expectedOutcome ?? "")
        _acceptanceCriteria = State(initialValue: existing?.acceptanceCriteria ?? "")
        _targetWeek = State(initialValue: existing?.targetWeek ?? cycle.executionWeeks)
        _metricName = State(initialValue: m?.name ?? "核心交付成果")
        _metricKind = State(initialValue: m?.kind ?? .count)
        _metricUnit = State(initialValue: m?.unit ?? "篇")
        _targetCountText = State(initialValue: String(m?.targetCount ?? 6))
        _startValueText = State(initialValue: m?.startValue.map { String($0) } ?? "")
        _targetValueText = State(initialValue: m?.targetValue.map { String($0) } ?? "")
        _weeklyTargetText = State(initialValue: String(m?.weeklyTargetCount ?? 3))
        _requiresEvidence = State(initialValue: m?.requiresEvidence ?? true)
        _domain = State(initialValue: existing?.domain ?? "")
        _descriptionText = State(initialValue: existing?.description ?? "")
        _motivation = State(initialValue: existing?.motivation ?? "")
        _willingInvestment = State(initialValue: existing?.willingInvestment ?? "")
        _tradeoffs = State(initialValue: existing?.tradeoffs ?? "")
        _dependenciesNote = State(initialValue: existing?.dependenciesNote ?? "")
        _blockerNote = State(initialValue: existing?.blockerNote ?? "")
        _contingencyNote = State(initialValue: existing?.contingencyNote ?? "")
    }

    private var fixedCriteria: Bool { existing != nil && cycle.status != .draft }

    private var editedFields: [String] {
        [title, expectedOutcome, acceptanceCriteria, String(targetWeek), metricKind.rawValue,
         metricName, metricUnit, targetCountText, startValueText, targetValueText, weeklyTargetText,
         String(requiresEvidence), domain, descriptionText, motivation, willingInvestment,
         tradeoffs, dependenciesNote, blockerNote, contingencyNote]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            HStack {
                Label(existing == nil ? "新建周期目标" : "编辑周期目标", systemImage: GoalsUI.icon)
                    .font(.title3.weight(.semibold))
                Spacer()
                Text("推荐每周期 1–3 个核心目标（共享容量）")
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            .padding(PlannerLayout.margin)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    labeled("目标名称*", highlighted: errorField == "目标名称") {
                        TextField("例如：12 周内完成 6 篇可独立复现的技术文章", text: $title)
                            .textFieldStyle(.roundedBorder)
                    }
                    labeled("期望结果*", highlighted: errorField == "期望结果") {
                        TextField("完成后的可核验交付结果", text: $expectedOutcome, axis: .vertical)
                            .lineLimit(2...3).textFieldStyle(.roundedBorder)
                    }
                    if fixedCriteria {
                        Text("已启用的目标请从「调整指标与目标值」修改验收条件、目标值或单位，并记录原因。")
                            .font(.caption).foregroundStyle(Ink.secondary)
                    }
                    labeled("验收条件*", highlighted: errorField == "验收条件") {
                        TextField("例如：每篇包含原理、操作、异常及复现记录，验收通过才计入成果", text: $acceptanceCriteria, axis: .vertical)
                            .lineLimit(2...4).textFieldStyle(.roundedBorder)
                    }
                    .disabled(fixedCriteria)

                    HStack(spacing: MistLayout.interval) {
                        labeled("主指标类型*", highlighted: false) {
                            Picker("", selection: $metricKind) {
                                ForEach(GoalMetricKind.allCases, id: \.self) { kind in
                                    Text(kind.label).tag(kind)
                                }
                            }
                            .labelsHidden()
                        }
                        labeled("指标名称*", highlighted: errorField == "指标名称") {
                            TextField("指标名称", text: $metricName).textFieldStyle(.roundedBorder)
                        }
                        labeled("截止周*", highlighted: errorField == "截止周") {
                            Stepper("第 \(targetWeek) 周", value: $targetWeek, in: 1...cycle.executionWeeks)
                        }
                    }
                    .disabled(fixedCriteria)

                    metricParametersView.disabled(fixedCriteria)
                    Toggle("要求验收证据（缺失依据时仅存待验证，不增加成果数）", isOn: $requiresEvidence)
                        .disabled(fixedCriteria)

                    DisclosureGroup("领域、动机与取舍（默认不进入对外报告）") {
                        VStack(alignment: .leading, spacing: MistLayout.gap) {
                            labeled("目标领域（可选）", highlighted: errorField == "目标领域") {
                                TextField("自定义领域，例如：技术积累 / 健康 / 产品", text: $domain).textFieldStyle(.roundedBorder)
                            }
                            labeled("目标说明", highlighted: false) {
                                TextField("补充背景说明", text: $descriptionText, axis: .vertical).lineLimit(2...4).textFieldStyle(.roundedBorder)
                            }
                            labeled("为什么做（动机）", highlighted: false) {
                                TextField("私密动机，默认不导出", text: $motivation, axis: .vertical).lineLimit(2...3).textFieldStyle(.roundedBorder)
                            }
                            labeled("愿意投入什么", highlighted: false) {
                                TextField("例如：每周保留 4.5 小时专注写作时段", text: $willingInvestment).textFieldStyle(.roundedBorder)
                            }
                            labeled("需要减少什么（取舍）", highlighted: false) {
                                TextField("例如：减少零散临时会议", text: $tradeoffs).textFieldStyle(.roundedBorder)
                            }
                        }
                        .padding(.top, MistLayout.gap)
                    }

                    DisclosureGroup("依赖、阻塞与预案") {
                        VStack(alignment: .leading, spacing: MistLayout.gap) {
                            labeled("依赖", highlighted: false) {
                                TextField("外部或前置依赖", text: $dependenciesNote).textFieldStyle(.roundedBorder)
                            }
                            labeled("阻塞原因", highlighted: false) {
                                TextField("已知风险或阻塞", text: $blockerNote).textFieldStyle(.roundedBorder)
                            }
                            labeled("预案", highlighted: false) {
                                TextField("遇到延期或阻塞时的替代方案", text: $contingencyNote).textFieldStyle(.roundedBorder)
                            }
                        }
                        .padding(.top, MistLayout.gap)
                    }

                    if let errorMessage {
                        Text("\(errorField.map { "\($0)：" } ?? "")\(errorMessage)")
                            .font(.callout).foregroundStyle(.red)
                    }
                }
                .padding(PlannerLayout.margin)
            }
            .background(Ink.paper)

            Divider()
            HStack {
                Spacer()
                Button("取消") {
                    if dirty { confirmDiscard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button("保存目标") { save() }
                    .mistPrimaryAction()
                    .keyboardShortcut(.defaultAction)
            }
            .padding(PlannerLayout.margin)
        }
        .frame(width: 600, height: 560)
        .mistSheet().foregroundStyle(Ink.primary)
        .interactiveDismissDisabled(dirty)
        .onChange(of: editedFields) { _, _ in dirty = true }
        .alert("离开目标编辑？", isPresented: $confirmDiscard) {
            Button("继续编辑", role: .cancel) {}
            Button(cycle.status == .draft ? "保存草稿" : "保存目标") { save() }
            Button("放弃修改", role: .destructive) { dismiss() }
        } message: {
            Text("当前目标编辑页有未保存的改动。")
        }
    }

    @ViewBuilder
    private var metricParametersView: some View {
        HStack(spacing: MistLayout.interval) {
            switch metricKind {
            case .count:
                labeled("目标数量*", highlighted: errorField == "目标数量") {
                    TextField("6", text: $targetCountText).textFieldStyle(.roundedBorder).frame(width: 90)
                }
                labeled("单位*", highlighted: errorField == "指标单位") {
                    TextField("篇", text: $metricUnit).textFieldStyle(.roundedBorder).frame(width: 90)
                }
            case .increase, .decrease:
                labeled("起始值*", highlighted: errorField == "起始值") {
                    TextField(metricKind == .increase ? "60" : "5", text: $startValueText).textFieldStyle(.roundedBorder).frame(width: 90)
                }
                labeled("目标值*", highlighted: errorField == "目标值") {
                    TextField(metricKind == .increase ? "80" : "2", text: $targetValueText).textFieldStyle(.roundedBorder).frame(width: 90)
                }
                labeled("单位*", highlighted: errorField == "指标单位") {
                    TextField(metricKind == .increase ? "%" : "秒", text: $metricUnit).textFieldStyle(.roundedBorder).frame(width: 80)
                }
            case .habit:
                labeled("每周次数*", highlighted: errorField == "每周次数") {
                    TextField("3", text: $weeklyTargetText).textFieldStyle(.roundedBorder).frame(width: 90)
                }
                labeled("单位", highlighted: errorField == "指标单位") {
                    TextField("次", text: $metricUnit).textFieldStyle(.roundedBorder).frame(width: 80)
                }
            case .milestone:
                Text("保存后在目标详情中添加必需里程碑节点，逐项验收，不混合平均分数。")
                    .font(.caption).foregroundStyle(Ink.secondary)
            case .manual:
                Text("定性目标仅保留通过 / 未通过 / 待验证状态，不生成虚假百分比。")
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
        }
    }

    private func labeled<Content: View>(_ text: String, highlighted: Bool, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.caption.weight(.medium)).foregroundStyle(highlighted ? .red : Ink.secondary)
            content()
        }
    }

    private func save() {
        errorField = nil
        errorMessage = nil
        do {
            guard goalStore.generation == baseRevision else { throw GoalCyclePolicy.archiveStale }
            let metric: GoalMetric
            if fixedCriteria, let existing {
                metric = existing.primaryMetric
            } else {
                metric = try buildMetric(id: existing?.primaryMetric.id ?? UUID())
            }
            if var updated = existing {
                updated.title = title.clean
                updated.expectedOutcome = expectedOutcome
                updated.domain = domain.clean
                updated.description = descriptionText
                updated.motivation = motivation
                updated.willingInvestment = willingInvestment
                updated.tradeoffs = tradeoffs
                updated.dependenciesNote = dependenciesNote
                updated.blockerNote = blockerNote
                updated.contingencyNote = contingencyNote
                if cycle.status == .draft {
                    updated.acceptanceCriteria = acceptanceCriteria
                    updated.targetWeek = targetWeek
                    updated.primaryMetric = metric
                    updated.originalPrimaryMetric = metric
                }
                try goalStore.updateGoal(updated, expectedRevision: baseRevision)
                onSaved(goalStore.goals.first { $0.id == updated.id } ?? updated)
            } else {
                let item = GoalItem(
                    cycleID: cycle.id,
                    title: title.clean,
                    domain: domain.clean,
                    sortOrder: goalStore.goals(in: cycle.id).count,
                    expectedOutcome: expectedOutcome,
                    acceptanceCriteria: acceptanceCriteria,
                    description: descriptionText,
                    targetWeek: targetWeek,
                    motivation: motivation,
                    willingInvestment: willingInvestment,
                    tradeoffs: tradeoffs,
                    primaryMetric: metric,
                    dependenciesNote: dependenciesNote,
                    blockerNote: blockerNote,
                    contingencyNote: contingencyNote
                )
                let saved = try goalStore.addGoal(item, expectedRevision: baseRevision)
                onSaved(saved)
            }
            dirty = false
            dismiss()
        } catch let err as GoalCyclePolicy.ValidationError {
            errorField = err.field
            errorMessage = err.message
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func buildMetric(id: UUID) throws -> GoalMetric {
        let countVal = Int(targetCountText.clean)
        let startVal = Double(startValueText.clean)
        let targetVal = Double(targetValueText.clean)
        let habitVal = Int(weeklyTargetText.clean)
        let metric = GoalMetric(
            id: id,
            name: metricName.clean,
            kind: metricKind,
            unit: metricUnit.clean,
            required: true,
            startValue: (metricKind == .increase || metricKind == .decrease) ? startVal : nil,
            targetValue: (metricKind == .increase || metricKind == .decrease) ? targetVal : nil,
            targetCount: metricKind == .count ? countVal : nil,
            weeklyTargetCount: metricKind == .habit ? habitVal : nil,
            requiresEvidence: requiresEvidence,
            collectionMethod: existing?.primaryMetric.collectionMethod ?? "",
            checkWeeks: existing?.primaryMetric.checkWeeks ?? cycle.checkpointWeeks
        )
        try metric.validate(executionWeeks: cycle.executionWeeks)
        return metric
    }
}

// MARK: - Observation Recording & Adjustment Sheets

struct GoalObservationSheet: View {
    @ObservedObject var goalStore: GoalStore
    let cycle: GoalCycle
    let goal: GoalItem
    let metric: GoalMetric
    @Environment(\.dismiss) private var dismiss

    @UIState private var baseRevision: UUID
    @UIState private var selectedMilestoneID: UUID?
    private let editingMilestone: Bool
    @UIState private var effectiveDate = Date.now
    @UIState private var deliverableKey = ""
    @UIState private var numericText = ""
    @UIState private var countText = "1"
    @UIState private var verdict: GoalVerdict = .passed
    @UIState private var evidenceSummary = ""
    @UIState private var note = ""
    @UIState private var error: String?

    init(goalStore: GoalStore, cycle: GoalCycle, goal: GoalItem, metric: GoalMetric, milestone: GoalMilestone? = nil) {
        self.goalStore = goalStore
        self.cycle = cycle
        self.goal = goal
        self.metric = metric
        editingMilestone = milestone != nil || metric.kind == .milestone
        _baseRevision = State(initialValue: goalStore.generation)
        let initial = milestone ?? (metric.kind == .milestone ? goal.milestones.first : nil)
        _selectedMilestoneID = State(initialValue: initial?.id)
        _verdict = State(initialValue: initial?.verdict ?? .passed)
    }

    private var selectedNode: GoalMilestone? {
        goal.milestones.first { $0.id == selectedMilestoneID }
    }

    @ViewBuilder private var input: some View {
        if editingMilestone {
            if goal.milestones.isEmpty {
                Text("请先在目标详情添加里程碑，再核验成果。").foregroundStyle(Ink.secondary)
            } else {
                Picker("验收节点", selection: $selectedMilestoneID) {
                    ForEach(goal.milestones) { node in
                        Text("第 \(node.weekIndex) 周 · \(node.title)").tag(Optional(node.id))
                    }
                }
                .onChange(of: selectedMilestoneID) { _, _ in
                    verdict = selectedNode?.verdict ?? .pendingVerification
                    evidenceSummary = ""
                }
                if let node = selectedNode, !node.evidenceSummary.isEmpty || node.evidenceDocumentKey != nil {
                    Text("已有关联依据，留空将保留原记录。").font(.caption).foregroundStyle(Ink.secondary)
                }
            }
        } else {
            DatePicker("发生日期", selection: $effectiveDate, displayedComponents: [.date, .hourAndMinute])
                .environment(\.timeZone, TimeZone(identifier: cycle.timeZoneID) ?? .current)
            switch metric.kind {
            case .count:
                TextField("成果标识（必填，复验沿用同一标识）", text: $deliverableKey).textFieldStyle(.roundedBorder)
            case .increase, .decrease:
                TextField("观测值（单位：\(metric.unit)）", text: $numericText).textFieldStyle(.roundedBorder)
            case .habit:
                TextField("本次记录次数（非负整数）", text: $countText).textFieldStyle(.roundedBorder)
            case .manual, .milestone:
                EmptyView()
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Label("记录成果 · \(metric.name)", systemImage: "checkmark.seal")
                .font(.headline)
            input
            Picker("核验结论", selection: $verdict) {
                Text("通过").tag(GoalVerdict.passed)
                Text("待验证").tag(GoalVerdict.pendingVerification)
                Text("未通过").tag(GoalVerdict.failed)
            }
            .pickerStyle(.segmented)
            TextField(metric.requiresEvidence ? "验收依据（必填，缺失时仅存待验证）" : "验收依据（可选）", text: $evidenceSummary, axis: .vertical)
                .lineLimit(2...3).textFieldStyle(.roundedBorder)
            if !editingMilestone {
                TextField("补充说明（可选）", text: $note, axis: .vertical)
                    .lineLimit(2...3).textFieldStyle(.roundedBorder)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存成果") { submit() }.mistPrimaryAction()
                    .disabled(cycle.status == .archived || (editingMilestone && selectedNode == nil))
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 480)
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private func submit() {
        error = nil
        do {
            if editingMilestone {
                guard let node = selectedNode else {
                    throw GoalCyclePolicy.ValidationError(field: "里程碑", message: "请选择要验收的里程碑。")
                }
                let summary = evidenceSummary.clean.isEmpty ? node.evidenceSummary : evidenceSummary.clean
                let pending = metric.requiresEvidence && verdict == .passed && summary.clean.isEmpty && node.evidenceDocumentKey == nil
                try goalStore.updateMilestoneVerdict(
                    goalID: goal.id, milestoneID: node.id, verdict: pending ? .pendingVerification : verdict,
                    evidenceSummary: summary, evidenceDocumentKey: node.evidenceDocumentKey?.entryKey, expectedRevision: baseRevision
                )
                dismiss()
                return
            }
            let now = Date.now
            let kind: GoalObservationKind
            var val: Double?
            var cnt: Int?
            var key: String?
            switch metric.kind {
            case .count:
                kind = .deliverable
                key = try GoalCyclePolicy.validateSingleLine(
                    deliverableKey, field: "成果标识", limit: GoalCyclePolicy.maxDeliverableKey, allowEmpty: false
                )
                cnt = 1
            case .increase, .decrease:
                kind = .numeric
                guard let parsed = Double(numericText.clean), parsed.isFinite else {
                    throw GoalCyclePolicy.ValidationError(field: "观测值", message: "请输入有限数值。")
                }
                val = parsed
            case .habit:
                kind = .habitCount
                guard let parsed = Int(countText.clean), parsed >= 0 else {
                    throw GoalCyclePolicy.ValidationError(field: "次数", message: "请输入非负整数。")
                }
                cnt = parsed
            case .manual:
                kind = .manualVerdict
            case .milestone:
                throw GoalCyclePolicy.ValidationError(field: "里程碑", message: "请选择要验收的里程碑。")
            }
            let obs = GoalObservation(
                cycleID: cycle.id, goalID: goal.id, metricID: metric.id,
                kind: kind, deliverableKey: key, effectiveAt: effectiveDate, recordedAt: now,
                value: val, count: cnt, unit: metric.unit, verdict: verdict,
                note: note, evidenceSummary: evidenceSummary
            )
            _ = try goalStore.recordObservation(obs, expectedRevision: baseRevision)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct GoalAdjustTargetSheet: View {
    @ObservedObject var goalStore: GoalStore
    let cycle: GoalCycle
    let goal: GoalItem
    @Environment(\.dismiss) private var dismiss

    @UIState private var baseRevision: UUID
    @UIState private var targetText: String
    @UIState private var unit: String
    @UIState private var criteria: String
    @UIState private var reason = ""
    @UIState private var error: String?

    init(goalStore: GoalStore, cycle: GoalCycle, goal: GoalItem) {
        self.goalStore = goalStore
        self.cycle = cycle
        self.goal = goal
        _baseRevision = State(initialValue: goalStore.generation)
        _unit = State(initialValue: goal.primaryMetric.unit)
        _criteria = State(initialValue: goal.acceptanceCriteria)
        switch goal.primaryMetric.kind {
        case .count:
            _targetText = State(initialValue: String(goal.primaryMetric.targetCount ?? 1))
        case .increase, .decrease:
            _targetText = State(initialValue: goal.primaryMetric.targetValue.map { String($0) } ?? "")
        case .habit:
            _targetText = State(initialValue: String(goal.primaryMetric.weeklyTargetCount ?? 1))
        case .milestone, .manual:
            _targetText = State(initialValue: "")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Label("调整目标与指标（保留历史版本）", systemImage: "slider.horizontal.3").font(.headline)
            Text("调整后会保留原始版本、变更时间与理由，复盘时同时展示原始与调整后进展。单位变更时按段展示。")
                .font(.caption).foregroundStyle(Ink.secondary)
            if goal.primaryMetric.kind != .milestone && goal.primaryMetric.kind != .manual {
                HStack {
                    TextField("新目标值", text: $targetText).textFieldStyle(.roundedBorder)
                    TextField("单位", text: $unit).textFieldStyle(.roundedBorder).frame(width: 90)
                }
            }
            TextField("验收条件", text: $criteria, axis: .vertical).lineLimit(2...4).textFieldStyle(.roundedBorder)
            TextField("调整理由（必填）", text: $reason).textFieldStyle(.roundedBorder)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存调整") { commit() }.mistPrimaryAction()
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 480)
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private func commit() {
        error = nil
        do {
            var next = goal.primaryMetric
            next.unit = unit.clean
            switch next.kind {
            case .count:
                guard let v = Int(targetText.clean) else {
                    throw GoalCyclePolicy.ValidationError(field: "目标数量", message: "请输入正整数。")
                }
                next.targetCount = v
            case .increase, .decrease:
                guard let v = Double(targetText.clean), v.isFinite else {
                    throw GoalCyclePolicy.ValidationError(field: "目标值", message: "请输入有限数值。")
                }
                next.targetValue = v
            case .habit:
                guard let v = Int(targetText.clean) else {
                    throw GoalCyclePolicy.ValidationError(field: "每周次数", message: "请输入正整数。")
                }
                next.weeklyTargetCount = v
            case .milestone, .manual:
                break
            }
            _ = try goalStore.adjustGoal(goalID: goal.id, newMetric: next, newAcceptanceCriteria: criteria, reason: reason, expectedRevision: baseRevision)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Goal Detail View (Section 02 / 04 / 05 / 06 / 11)

/// Project membership only changes the order of the candidate list. Selecting a task
/// remains a separate action with its own occurrence and attribution checks.
@MainActor
enum GoalDetailAssociations {
    struct Project: Identifiable, Equatable {
        let id: String
        let label: String
        let linked: Bool
    }

    static func projects(in plans: PlanStore, goal: GoalItem, omniEnabled: Bool,
                         mounted: Set<UUID>) throws -> [Project] {
        guard plans.issue == nil else { throw PlanArchivePolicy.stale }
        let scope = try plans.preferences.workScope.resolve(catalog: omniEnabled ? plans.catalog : nil)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        var facets = [String: PlanFacet]()
        for item in plans.items where item.status.countsAsWork && !item.missing {
            guard GoalTaskAccess.allows(item, scope: scope, omniEnabled: omniEnabled, mountedLibraryIDs: mounted),
                  let facet = item.project,
                  omniEnabled || facet.id.hasPrefix(PlanPolicy.localPrefix) else { continue }
            try facet.validate()
            if let other = facets[facet.id], other != facet { throw PlanPolicy.invalid }
            facets[facet.id] = facet
        }
        let labels = try PlanProjectLabels(projects: Array(facets.values), display: .full)
        let linked = Set(goal.linkedProjectIDs)
        return facets.values.map {
            Project(id: $0.id, label: labels.fullLabel(for: $0), linked: linked.contains($0.id))
        }.sorted {
            if $0.linked != $1.linked { return $0.linked }
            return $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    static func toggle(_ project: Project, goalID: UUID, goals: GoalStore, plans: PlanStore,
                       goalRevision: UUID, planRevision: UUID, omniEnabled: Bool, mounted: Set<UUID>) throws {
        try plans.checkRevision(planRevision)
        guard plans.reportHome == goals.home, goals.generation == goalRevision,
              let goal = goals.goals.first(where: { $0.id == goalID }),
              project.linked || goal.status == .active else { throw GoalArchivePolicy.stale }
        guard try projects(in: plans, goal: goal, omniEnabled: omniEnabled, mounted: mounted).contains(project)
        else { throw PlanWorkScope.outside }
        try goals.setProjectLink(projectID: project.id, onGoal: goalID, linked: !project.linked,
                                 expectedRevision: goalRevision)
    }

    /// An empty view, unavailable archive, restricted scope or missing remote occurrence
    /// never establishes deletion. Use the complete installed snapshot and both IDs.
    static func deletedLocalLinks(_ links: [GoalTaskLink], in plans: PlanStore) -> [GoalTaskLink] {
        guard !links.isEmpty, plans.issue == nil, !plans.preferences.workScope.active,
              plans.reportDigest != ReportSourceStamp.digest(nil) else { return [] }
        let ids = Set(plans.items.map(\.id))
        let occurrences = Set(plans.items.map(\.reviewIdentity))
        return links.filter {
            $0.isActive && $0.origin == .local && $0.remoteID == nil &&
            $0.sourceDocumentKey == nil && $0.sourceLine == nil &&
            !ids.contains($0.taskID) && !occurrences.contains($0.reviewIdentity)
        }
    }

    static func unlinkDeleted(_ link: GoalTaskLink, goals: GoalStore, plans: PlanStore,
                              goalRevision: UUID, planRevision: UUID) throws {
        try plans.checkRevision(planRevision)
        guard plans.reportHome == goals.home, goals.links.contains(link),
              !deletedLocalLinks([link], in: plans).isEmpty else { throw PlanArchivePolicy.stale }
        try goals.unlinkTask(linkID: link.id, expectedRevision: goalRevision)
    }
}

struct GoalDetailView: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let goal: GoalItem
    let currentWeekIndex: Int
    let onOpenTask: (PlanItem) -> Void
    let onOpenDocument: (EntryKey) -> Void
    let onOpenOutlineBreakdown: () -> Void
    let onBack: () -> Void

    @UIState private var showEditGoal = false
    @UIState private var showRecordObservation = false
    @UIState private var showAdjustTarget = false
    @UIState private var showLinkTask = false
    @UIState private var showQuickBreakdown = false
    @UIState private var showAddMilestone = false
    @UIState private var quickTaskTitle = ""
    @UIState private var quickTaskMinutes = ""
    @UIState private var milestoneTarget: GoalMilestone?
    @UIState private var milestoneRevision: UUID?
    @UIState private var actionRevision: UUID?
    @UIState private var linkPlanRevision: UUID?
    @UIState private var showProjectChoices = false
    @UIState private var taskQuery = ""
    @UIState private var linkError: String?
    @UIState private var confirmAbandonLink = false
    @UIState private var newMilestoneTitle = ""
    @UIState private var newMilestoneWeek = GoalCyclePolicy.executionWeeksRange.lowerBound
    @UIState private var newMilestoneExpected = ""
    @UIState private var revokeTarget: GoalObservation?
    @UIState private var revokeReason = ""
    @UIState private var statusChangeTarget: GoalStatus?
    @UIState private var statusChangeReason = ""
    @UIState private var feedback: String?
    @UIState private var showCreateAction = false
    @UIState private var showWeekCommitment = false

    private enum ActionCopy {
        static let sectionTitle = "关联行动与拆解"
        static let newTaskButton = "新建任务…"
        static let quickBreakdownButton = "快速新建本地任务"
        static let linkExistingButton = "关联任务或项目…"
        static let outlineBreakdownButton = "从大纲或文件夹拆解…"
        static let unscheduled = "未排期"
        static let primaryAttribution = "主要归属"
        static let relatedAttribution = "关联贡献"
        static let viewTaskButton = "查看任务"
        static let unlinkButton = "取消关联"
        static let emptyObservations = "数量累计目标可为任务开启「完成计入成果」。需要证据的成果会先进入待验证。其他任务请用「记录成果」手动验收。"
        static let commitBlockedIssue = "目标数据存在异常，当前为只读状态，不可确认周承诺。"
        static let commitBlockedArchived = "当前周期已归档，不可确认周承诺。"
        static let commitBlockedDraft = "当前周期仍为草稿，启用周期后才可确认周承诺。"
        static let commitBlockedNotEffective = "当前周期未到生效时间或未处于进行中状态，暂不可确认周承诺。"

        static func sectionTitleCount(_ count: Int) -> String {
            "关联行动与拆解（\(count)）"
        }

        static func candidateWeekCaption(_ weekIndex: Int) -> String {
            "当前候选周：第 \(weekIndex) 周"
        }

        static func candidateWeekBadge(_ weekIndex: Int) -> String {
            "候选第 \(weekIndex) 周"
        }

        static func commitButton(_ weekIndex: Int) -> String {
            "确认第 \(weekIndex) 周承诺…"
        }

        static func commitBlockedSettled(_ weekIndex: Int) -> String {
            "第 \(weekIndex) 周已结算，不可重复确认承诺。"
        }

        static func commitBlockedMissingWindow(_ weekIndex: Int) -> String {
            "未找到第 \(weekIndex) 周对应的周窗口，暂不可确认承诺。"
        }

        static func plannedDate(_ date: Date?) -> String {
            guard let date else { return unscheduled }
            return "计划 \(date.formatted(date: .abbreviated, time: .omitted))"
        }

        static func savedFallback(for item: PlanItem) -> String {
            if let planned = item.planned {
                return "已保存「\(item.title)」（\(plannedDate(planned))）。"
            }
            return "已保存「\(item.title)」（\(unscheduled)，可在计划中心待排栏查看）。"
        }
    }

    private enum WeekCommitmentAvailability {
        case ready(GoalWeekWindow)
        case blocked(String)
    }

    private var readOnly: Bool {
        cycle.status == .archived || goalStore.issue != nil ||
        goalStore.cycles.first(where: { $0.id == cycle.id })?.status == .archived
    }

    private struct Instance: Hashable {
        let origin: GoalSourceOrigin
        let reviewIdentity: UUID

        init(_ item: PlanItem) {
            origin = GoalStore.sourceOrigin(for: item.origin)
            reviewIdentity = item.reviewIdentity
        }

        init(_ link: GoalTaskLink) {
            origin = link.origin
            reviewIdentity = link.reviewIdentity
        }
    }

    private struct VisibleLink: Identifiable {
        let link: GoalTaskLink
        let item: PlanItem
        var id: UUID { link.id }
    }

    private struct DetailScope {
        var links: [VisibleLink] = []
        var deleted: [GoalTaskLink] = []
        var limited = false
    }

    private var visibleTasks: [PlanItem] {
        GoalTaskAccess.visibleItems(model: model, store: planStore)
    }

    /// Build the scoped occurrence index once for the page, never one lookup per rendered row.
    private var detailScope: DetailScope {
        let visible = visibleTasks
        let byInstance = Dictionary(visible.map { (Instance($0), $0) }, uniquingKeysWith: { first, _ in first })
        let mounted = Set(model.shelves.map(\.id))
        func available(_ key: GoalDocumentRef?) -> Bool {
            key.map { mounted.contains($0.library) } ?? true
        }
        var result = DetailScope()
        var unavailableLinks = [GoalTaskLink]()
        for link in goalStore.links(for: cycle.id) where link.goalID == goal.id {
            guard let task = byInstance[Instance(link)], available(link.sourceDocumentKey) else {
                result.limited = true
                unavailableLinks.append(link)
                continue
            }
            result.links.append(VisibleLink(link: link, item: task))
        }
        result.deleted = GoalDetailAssociations.deletedLocalLinks(unavailableLinks, in: planStore)
        let ids = Set(visible.map(\.id))
        let remoteIDs = Set(visible.compactMap(\.remoteID))
        result.limited = result.limited || goal.materialKeys.contains { !available($0) }
            || goal.milestones.contains { node in
                !available(node.evidenceDocumentKey) || node.linkedTaskID.map { !ids.contains($0) } == true
            }
            || goalStore.observations.contains { obs in
                guard obs.goalID == goal.id else { return false }
                if !available(obs.evidenceDocumentKey) || obs.linkedTaskID.map({ !ids.contains($0) }) == true { return true }
                if obs.sourceOrigin == .omniFocus {
                    guard model.omniEnabled, let remote = obs.remoteSourceID, remoteIDs.contains(remote) else { return true }
                }
                return false
            }
        return result
    }

    private func currentTask(_ item: PlanItem) throws -> PlanItem {
        guard let current = visibleTasks.first(where: { Instance($0) == Instance(item) }) else {
            throw PlanWorkScope.outside
        }
        return current
    }

    private var evaluation: GoalEvaluation? {
        try? GoalMetricEngine.evaluate(
            goal: goal,
            observations: goalStore.observations,
            cycle: cycle,
            currentWeekIndex: currentWeekIndex,
            now: .now
        )
    }

    private var goalObservations: [GoalObservation] {
        goalStore.observations
            .filter { $0.goalID == goal.id }
            .sorted { $0.effectiveAt > $1.effectiveAt }
    }

    var body: some View {
        let scope = detailScope
        return ScrollView {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                headerSection(limited: scope.limited)
                if let feedback {
                    Text(feedback).font(.callout).foregroundStyle(Ink.accent)
                }
                if scope.limited {
                    Text(GoalCyclePolicy.restrictedSummaryNotice).foregroundStyle(Ink.secondary)
                } else {
                    if let eval = evaluation { metricCard(eval) }
                    milestonesSection
                }
                linkedActionsSection(scope)
                if !scope.limited {
                    observationsSection
                    if !goal.revisions.isEmpty { revisionsSection }
                }
            }
            .padding(PlannerLayout.margin)
        }
        .background(Ink.paper)
        .sheet(isPresented: $showEditGoal) {
            GoalEditorSheet(goalStore: goalStore, cycle: cycle, existing: goal) { _ in }
        }
        .sheet(isPresented: $showRecordObservation) {
            if !scope.limited && !readOnly {
                GoalObservationSheet(goalStore: goalStore, cycle: cycle, goal: goal, metric: goal.primaryMetric)
            } else {
                unavailableSheet { showRecordObservation = false }
            }
        }
        .sheet(item: $milestoneTarget) { node in
            if !scope.limited && !readOnly {
                GoalObservationSheet(goalStore: goalStore, cycle: cycle, goal: goal, metric: goal.primaryMetric, milestone: node)
            } else {
                unavailableSheet { milestoneTarget = nil }
            }
        }
        .sheet(isPresented: $showAdjustTarget) {
            if !scope.limited && !readOnly {
                GoalAdjustTargetSheet(goalStore: goalStore, cycle: cycle, goal: goal)
            } else {
                unavailableSheet { showAdjustTarget = false }
            }
        }
        .sheet(isPresented: $showLinkTask) {
            if !readOnly {
                linkExistingTaskSheet
            } else {
                unavailableSheet { showLinkTask = false }
            }
        }
        .sheet(isPresented: $showCreateAction) {
            if !readOnly && goal.status == .active {
                GoalActionCreationSheet(
                    model: model,
                    cycle: cycle,
                    goal: goal,
                    weekIndex: currentWeekIndex,
                    onSaved: { (item: PlanItem, message: String?) in
                        showCreateAction = false
                        let note = message?.clean ?? ""
                        feedback = note.isEmpty ? ActionCopy.savedFallback(for: item) : note
                    }
                )
            } else {
                unavailableSheet { showCreateAction = false }
            }
        }
        .sheet(isPresented: $showWeekCommitment) {
            if case .ready(let window) = weekCommitmentAvailability {
                GoalCommitmentSheet(
                    model: model,
                    planStore: planStore,
                    goalStore: goalStore,
                    cycle: cycle,
                    weekWindow: window,
                    omniEnabled: model.omniEnabled
                ) { receipt in
                    feedback = receipt.errorMessage
                }
            } else {
                unavailableSheet { showWeekCommitment = false }
            }
        }
        .alert("放弃补关联？", isPresented: $confirmAbandonLink) {
            Button("取消", role: .cancel) {}
            Button("只放弃补关联", role: .destructive) {
                do {
                    try goalStore.discardPendingTaskLinks(for: goal.id)
                    feedback = "已有任务保留，已放弃本次补关联。"
                } catch { feedback = error.localizedDescription }
            }
        } message: { Text("已保存的任务和已建立的关联都会保留。") }
        .alert("撤回或更正成果验收", isPresented: Binding(get: { revokeTarget != nil }, set: { if !$0 { revokeTarget = nil } })) {
            TextField("更正/撤回原因（必填）", text: $revokeReason)
            Button("取消", role: .cancel) { revokeTarget = nil }
            Button("确认撤回", role: .destructive) {
                if let target = revokeTarget {
                    do {
                        guard !detailScope.limited else { throw PlanWorkScope.outside }
                        _ = try goalStore.correctObservation(observationID: target.id, newVerdict: .revoked, reason: revokeReason, expectedRevision: actionRevision)
                        feedback = "已撤回该成果验收并保留修订记录。"
                    } catch { feedback = error.localizedDescription }
                }
                revokeTarget = nil
                revokeReason = ""
            }
        } message: {
            Text("撤回后保留原记录、时间、版本与原因，不会静默删除历史。")
        }
        .alert("更改目标状态", isPresented: Binding(get: { statusChangeTarget != nil }, set: { if !$0 { statusChangeTarget = nil } })) {
            TextField("说明原因（必填）", text: $statusChangeReason)
            Button("取消", role: .cancel) { statusChangeTarget = nil }
            Button("确认") {
                if let next = statusChangeTarget {
                    do {
                        try goalStore.setGoalStatus(goalID: goal.id, status: next, reason: statusChangeReason, expectedRevision: actionRevision)
                        feedback = "已更新目标状态为「\(next.label)」，所有任务与历史投入已保留。"
                    } catch { feedback = error.localizedDescription }
                }
                statusChangeTarget = nil
                statusChangeReason = ""
            }
        } message: {
            Text("暂停将停止新增推荐；终止或提前达成不会自动取消任何项目或任务。")
        }
    }

    private func unavailableSheet(close: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("目标已归档或数据范围已改变，请重新核对。")
            Button("关闭", action: close).keyboardShortcut(.cancelAction)
        }.padding(PlannerLayout.margin)
    }

    private func requestStatus(_ next: GoalStatus) {
        actionRevision = goalStore.generation
        statusChangeTarget = next
    }

    private func headerSection(limited: Bool) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Button { onBack() } label: {
                    Label("返回目标概览", systemImage: "chevron.left")
                }
                .buttonStyle(.plain).foregroundStyle(Ink.accent)
                Spacer()
                Text(goal.status.label)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Ink.sheet, in: Capsule())
                Button("记录成果") { showRecordObservation = true }.mistPrimaryAction()
                    .disabled(readOnly || limited)
                Menu("目标操作") {
                    Button("编辑目标信息…") { showEditGoal = true }
                    Button("调整指标与目标值…") { showAdjustTarget = true }
                        .disabled(cycle.status == .draft || limited)
                    Divider()
                    if goal.status == .active {
                        Button("暂停目标…") { requestStatus(.paused) }
                        Button("确认达成…") { requestStatus(.achieved) }.disabled(limited)
                        Button("终止投入…") { requestStatus(.terminated) }
                    } else if goal.status == .paused {
                        Button("恢复推进…") { requestStatus(.active) }
                    }
                }
                .fixedSize().disabled(readOnly)
            }
            Text(verbatim: goal.title).font(.title2.weight(.semibold))
            Text(verbatim: goal.expectedOutcome).font(.callout).foregroundStyle(Ink.secondary)
            Text("验收条件：\(goal.acceptanceCriteria)").font(.caption).foregroundStyle(Ink.secondary)
        }
    }

    private func metricCard(_ eval: GoalEvaluation) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(alignment: .firstTextBaseline) {
                Text(eval.primary.metricName).font(.headline)
                Spacer()
                Text(eval.primary.primaryDisplay).font(.title2.weight(.bold)).monospacedDigit()
            }
            if let bar = eval.primary.clampedBarFraction {
                ProgressView(value: bar).tint(Ink.accent)
            }
            Text(eval.primary.detailDisplay).font(.caption).foregroundStyle(Ink.secondary)
            if let orig = eval.originalPrimary {
                Text("原始口径对照：\(orig.primaryDisplay) · \(orig.detailDisplay)")
                    .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
            }
            if !eval.incompatibleSegments.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("单位变更分段展示").font(.caption.weight(.semibold))
                    ForEach(eval.incompatibleSegments) { seg in
                        Text("\(seg.periodLabel)：\(seg.summary)（\(seg.unit)）").font(.caption).foregroundStyle(Ink.secondary)
                    }
                }
            }
            if let stage = eval.nextStageExpectation, let gap = stage.gapDescription {
                Label(gap, systemImage: "flag").font(.caption).foregroundStyle(stage.isPastDue ? PlanCalendarLayout.amber : Ink.secondary)
            }
            if eval.outsideCycleObservationCount > 0 {
                Text("另有 \(eval.outsideCycleObservationCount) 条周期外观察（仅作前情/后续说明，不计入周期成果）")
                    .font(.caption2).foregroundStyle(Ink.secondary)
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private var milestonesSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text("阶段里程碑（\(goal.milestones.count)）").font(.headline)
                Spacer()
                Button("添加节点") {
                    if !showAddMilestone {
                        milestoneRevision = goalStore.generation
                        newMilestoneWeek = min(cycle.executionWeeks, max(currentWeekIndex, GoalCyclePolicy.executionWeeksRange.lowerBound))
                    }
                    showAddMilestone.toggle()
                }.font(.caption).disabled(readOnly)
            }
            if showAddMilestone && !readOnly {
                HStack {
                    Stepper("第 \(newMilestoneWeek) 周", value: $newMilestoneWeek, in: 1...cycle.executionWeeks).fixedSize()
                    TextField("节点标题", text: $newMilestoneTitle).textFieldStyle(.roundedBorder)
                    TextField("预期成果", text: $newMilestoneExpected).textFieldStyle(.roundedBorder).frame(width: 120)
                    Button("添加") {
                        var copy = goal
                        copy.milestones.append(GoalMilestone(weekIndex: newMilestoneWeek, title: newMilestoneTitle.clean, expectedLabel: newMilestoneExpected.clean))
                        do {
                            try goalStore.updateGoal(copy, expectedRevision: milestoneRevision)
                            newMilestoneTitle = ""
                            newMilestoneExpected = ""
                            showAddMilestone = false
                        } catch { feedback = error.localizedDescription }
                    }
                }
            }
            ForEach(goal.milestones.sorted { $0.weekIndex < $1.weekIndex }) { ms in
                HStack {
                    Text("第 \(ms.weekIndex) 周").font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary).frame(width: 52, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: ms.title).font(.callout.weight(.medium))
                        if !ms.expectedLabel.isEmpty {
                            Text(ms.expectedLabel).font(.caption).foregroundStyle(Ink.secondary)
                        }
                    }
                    Spacer()
                    Text(ms.verdict.label).font(.caption)
                    Button("核验…") { milestoneTarget = ms }.disabled(readOnly)
                }
                .padding(MistLayout.gap)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
    }

    private var weekCommitmentAvailability: WeekCommitmentAvailability {
        if goalStore.issue != nil {
            return .blocked(ActionCopy.commitBlockedIssue)
        }
        if readOnly {
            return .blocked(ActionCopy.commitBlockedArchived)
        }
        if cycle.status == .draft {
            return .blocked(ActionCopy.commitBlockedDraft)
        }
        let effectiveStatus = cycle.effectiveStatus(at: goalStore.clock())
        if effectiveStatus == .archived {
            return .blocked(ActionCopy.commitBlockedArchived)
        }
        if effectiveStatus != .active && effectiveStatus != .scheduled {
            return .blocked(ActionCopy.commitBlockedNotEffective)
        }
        if goalStore.settlement(in: cycle.id, weekIndex: currentWeekIndex) != nil {
            return .blocked(ActionCopy.commitBlockedSettled(currentWeekIndex))
        }
        guard let window = (try? GoalCycleCalendar.windows(for: cycle))?.first(where: { $0.index == currentWeekIndex }) else {
            return .blocked(ActionCopy.commitBlockedMissingWindow(currentWeekIndex))
        }
        do {
            _ = try GoalConfirmationStamp.capture(
                cycle: cycle,
                window: window,
                planStore: planStore,
                goalStore: goalStore,
                omniEnabled: model.omniEnabled,
                mounted: Set(model.shelves.map(\.id))
            )
        } catch {
            return .blocked(error.localizedDescription)
        }
        return .ready(window)
    }

    private var weekCommitmentBar: some View {
        let availability = weekCommitmentAvailability
        let canCommit: Bool
        let blockedReason: String?
        switch availability {
        case .ready:
            canCommit = true
            blockedReason = nil
        case .blocked(let reason):
            canCommit = false
            blockedReason = reason
        }
        return adaptiveRow {
            Button(ActionCopy.commitButton(currentWeekIndex)) {
                guard case .ready = weekCommitmentAvailability else { return }
                showWeekCommitment = true
            }
            .font(.caption)
            .fixedSize()
            .disabled(!canCommit)
            if let blockedReason {
                Text(blockedReason)
                    .font(.caption2)
                    .foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    @ViewBuilder
    private func adaptiveRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if #available(macOS 13.0, *) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: MistLayout.gap) {
                    content()
                }
                VStack(alignment: .leading, spacing: MistLayout.gap) {
                    content()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func linkedActionsSection(_ scope: DetailScope) -> some View {
        let pending = goalStore.pendingReceipt?.needsLinkRetry == true
        let canStartCreate = !readOnly && goal.status == .active && !pending
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(alignment: .firstTextBaseline, spacing: MistLayout.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(scope.limited ? ActionCopy.sectionTitle : ActionCopy.sectionTitleCount(scope.links.count))
                        .font(.headline)
                    Text(ActionCopy.candidateWeekCaption(currentWeekIndex))
                        .font(.caption)
                        .foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: MistLayout.gap)
                let isEditableCycle: () -> Bool = {
                    switch cycle.effectiveStatus(at: goalStore.clock()) {
                    case .draft, .scheduled, .active: return true
                    default: return false
                    }
                }
                let canCreate = canStartCreate && isEditableCycle()
                Button(ActionCopy.newTaskButton) {
                    guard canStartCreate && isEditableCycle() else { return }
                    showCreateAction = true
                }
                .mistPrimaryAction()
                .fixedSize()
                .disabled(!canCreate)
            }
            adaptiveRow {
                Button(ActionCopy.quickBreakdownButton) { showQuickBreakdown.toggle() }
                    .font(.caption)
                    .fixedSize()
                    .disabled(readOnly || pending)
                Button(ActionCopy.linkExistingButton) {
                    linkError = nil
                    taskQuery = ""
                    showProjectChoices = false
                    actionRevision = goalStore.generation
                    linkPlanRevision = planStore.generation
                    showLinkTask = true
                }
                .font(.caption)
                .fixedSize()
                .disabled(readOnly)
                Button(ActionCopy.outlineBreakdownButton) { onOpenOutlineBreakdown() }
                    .font(.caption)
                    .fixedSize()
                    .disabled(readOnly || pending)
            }
            weekCommitmentBar
            if showQuickBreakdown && !readOnly && !pending {
                VStack(alignment: .leading, spacing: MistLayout.gap) {
                    TextField("输入纸屿本地任务标题（可暂不指定项目和日期）", text: $quickTaskTitle).textFieldStyle(.roundedBorder)
                    HStack(spacing: MistLayout.gap) {
                        TextField("估时(分)", text: $quickTaskMinutes).textFieldStyle(.roundedBorder).frame(width: 72)
                        Spacer(minLength: MistLayout.gap)
                        Button("创建并关联", action: createTask)
                            .fixedSize()
                            .disabled(quickTaskTitle.clean.isEmpty)
                    }
                }
            }
            if let receipt = goalStore.pendingTaskReceipt(for: goal.id) {
                adaptiveRow {
                    Label("该目标有未完成的任务关联", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                    Button("仅重试补全关联") { retryLinks(receipt) }
                        .fixedSize()
                        .disabled(readOnly)
                    Button("放弃补关联…") { confirmAbandonLink = true }
                        .fixedSize()
                }
                .padding(MistLayout.gap)
                .background(PlanCalendarLayout.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            } else if pending {
                Text("已有待补全的任务关联，请到对应目标完成或放弃关联。").font(.caption)
            }
            ForEach(scope.links) { entry in
                linkedActionRow(entry, limited: scope.limited, pending: pending)
            }
            if !readOnly && !scope.deleted.isEmpty {
                let planRevision = planStore.generation
                let goalRevision = goalStore.generation
                ForEach(scope.deleted) { link in
                    HStack {
                        Text("本机任务已删除 · \(link.linkedAt.formatted(date: .abbreviated, time: .shortened)) 关联")
                        Spacer()
                        Button("解除失效关联") {
                            do {
                                try GoalDetailAssociations.unlinkDeleted(link, goals: goalStore, plans: planStore,
                                    goalRevision: goalRevision, planRevision: planRevision)
                                feedback = "已解除失效关联，保留原周承诺和历史记录。"
                            } catch { feedback = error.localizedDescription }
                        }
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func createTask() {
        let minutes = Int(quickTaskMinutes.clean)
        let range = PlanCapacitySettings.estimatedRange
        if !quickTaskMinutes.clean.isEmpty, minutes.map({ range.contains($0) }) != true {
            feedback = "估时请输入 \(range.lowerBound) 至 \(range.upperBound) 的整数分钟，或留空。"
            return
        }
        let outcome = goalStore.createLocalTaskAndLink(
            title: quickTaskTitle.clean, estimatedMinutes: minutes,
            toGoal: goal.id, candidateWeekIndex: currentWeekIndex, in: planStore
        )
        if outcome.task != nil { quickTaskTitle = "" }
        feedback = outcome.receipt.linkArtifactStatus == .succeeded
            ? "已创建本地任务并关联至目标。" : outcome.receipt.errorMessage
    }

    private func retryLinks(_ receipt: GoalMultiStepReceipt) {
        do {
            let completed = try goalStore.retryMissingTaskLinks(
                receipt: receipt, toGoal: goal.id, candidateWeekIndex: nil, in: planStore,
                visibleItems: visibleTasks, mountedLibraryIDs: Set(model.shelves.map(\.id))
            )
            feedback = completed.linkArtifactStatus == .succeeded
                ? "已按原任务与候选周补全关联。" : completed.errorMessage
        } catch { feedback = error.localizedDescription }
    }

    private func linkedActionRow(_ entry: VisibleLink, limited: Bool, pending: Bool) -> some View {
        let canEditRow = !readOnly && !limited
        let showOutcomeControl = canEditRow && goal.primaryMetric.kind == .count
        let canEditCycle: Bool = {
            switch cycle.effectiveStatus(at: goalStore.clock()) {
            case .draft, .scheduled, .active: return true
            default: return false
            }
        }()
        let showOmniBinding = canEditRow
            && goal.status == .active
            && canEditCycle
            && entry.link.origin == .local
            && entry.item.origin == .local
            && model.omniEnabled
            && !pending
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(alignment: .top, spacing: MistLayout.gap) {
                Image(systemName: entry.item.status == .done ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(entry.item.status == .done ? Ink.completion : Ink.secondary)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: entry.item.title)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    adaptiveRow {
                        HStack(spacing: MistLayout.gap) {
                            Text(entry.item.origin.label)
                                .font(.caption2)
                                .foregroundStyle(Ink.secondary)
                            Text(ActionCopy.plannedDate(entry.item.planned))
                                .font(.caption2)
                                .foregroundStyle(entry.item.planned == nil ? PlanCalendarLayout.amber : Ink.secondary)
                            if let wk = entry.link.candidateWeekIndex {
                                Text(ActionCopy.candidateWeekBadge(wk))
                                    .font(.caption2)
                                    .foregroundStyle(Ink.secondary)
                            }
                        }
                        HStack(spacing: MistLayout.gap) {
                            Text(entry.link.isPrimaryGoal ? ActionCopy.primaryAttribution : ActionCopy.relatedAttribution)
                                .font(.caption2)
                                .foregroundStyle(entry.link.isPrimaryGoal ? Ink.accent : Ink.secondary)
                            if entry.item.actualSeconds > 0 {
                                Text("已投入 \(PlanWorkFormat.duration(entry.item.actualSeconds))")
                                    .font(.caption2)
                                    .foregroundStyle(Ink.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: MistLayout.gap) {
                Spacer(minLength: 0)
                Button(ActionCopy.viewTaskButton) {
                    do { onOpenTask(try currentTask(entry.item)) } catch { feedback = error.localizedDescription }
                }
                .font(.caption)
                .fixedSize()
                Button(ActionCopy.unlinkButton) {
                    do {
                        _ = try currentTask(entry.item)
                        try goalStore.unlinkTask(linkID: entry.link.id, expectedRevision: goalStore.generation)
                    } catch { feedback = error.localizedDescription }
                }
                .font(.caption)
                .foregroundStyle(Ink.secondary)
                .fixedSize()
                .disabled(readOnly)
            }
            if showOutcomeControl || showOmniBinding {
                Divider()
                adaptiveRow {
                    if showOutcomeControl {
                        GoalTaskOutcomeControl(
                            model: model,
                            goal: goal,
                            cycle: cycle,
                            link: entry.link,
                            item: entry.item
                        )
                    }
                    if showOmniBinding {
                        GoalOmniBindingButton(
                            model: model,
                            goal: goal,
                            cycle: cycle,
                            link: entry.link,
                            item: entry.item
                        )
                    }
                }
            }
        }
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private var observationsSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text("成果与观测记录（\(goalObservations.count)）").font(.headline)
            if goalObservations.isEmpty {
                Text(ActionCopy.emptyObservations)
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            ForEach(goalObservations) { obs in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(obs.verdict.label).font(.caption.weight(.semibold))
                            .foregroundStyle(obs.verdict == .passed ? Ink.completion : (obs.verdict == .revoked ? .red : PlanCalendarLayout.amber))
                        if let key = obs.deliverableKey { Text(verbatim: key).font(.callout.weight(.medium)).textSelection(.enabled) }
                        if let val = obs.value { Text("\(GoalMetricFormat.number(val))\(obs.unit)").font(.callout.monospacedDigit()) }
                        if let cnt = obs.count, obs.kind == .habitCount { Text("\(cnt)\(obs.unit)").font(.callout.monospacedDigit()) }
                        if obs.isOutsideCycle { Text("周期外说明").font(.caption2).foregroundStyle(Ink.secondary) }
                        Spacer()
                        Text("v\(obs.version)").font(.caption2).foregroundStyle(Ink.secondary)
                        if obs.verdict == .passed {
                            Button("撤回验收") {
                                actionRevision = goalStore.generation
                                revokeTarget = obs
                            }.font(.caption).disabled(readOnly)
                        }
                    }
                    if !obs.evidenceSummary.isEmpty {
                        Text("依据：\(obs.evidenceSummary)").font(.caption).foregroundStyle(Ink.secondary)
                    }
                    if let docRef = obs.evidenceDocumentKey {
                        Button("打开关联原文") {
                            guard !detailScope.limited else { feedback = GoalCyclePolicy.restrictedSummaryNotice; return }
                            onOpenDocument(docRef.entryKey)
                        }.font(.caption)
                    }
                    ForEach(obs.corrections) { corr in
                        Text("v\(corr.version) 更正：\(corr.previousVerdict.label) → \(corr.newVerdict.label)（\(corr.reason)）")
                            .font(.caption2).foregroundStyle(Ink.secondary)
                    }
                }
                .padding(MistLayout.gap)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
    }

    private var revisionsSection: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text("目标调整历史（\(goal.revisions.count)）").font(.headline)
            ForEach(goal.revisions) { rev in
                VStack(alignment: .leading, spacing: 2) {
                    Text("v\(rev.version) · \(rev.reason)").font(.callout.weight(.medium))
                    Text("调整时进展：\(rev.observedSummaryAtChange) · 单位兼容：\(rev.unitIncompatible ? "否（分段展示）" : "是")")
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
                .padding(MistLayout.gap)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            }
        }
    }

    private func link(_ item: PlanItem, primary: Bool) {
        do {
            guard let linkPlanRevision else { throw PlanArchivePolicy.stale }
            try planStore.checkRevision(linkPlanRevision)
            let current = try currentTask(item)
            guard current == item, !readOnly else { throw PlanArchivePolicy.stale }
            _ = try goalStore.linkTask(
                current, toGoal: goal.id, isPrimary: primary,
                candidateWeekIndex: currentWeekIndex, expectedRevision: actionRevision
            )
            showLinkTask = false
        } catch { linkError = error.localizedDescription }
    }

    private func toggleProject(_ project: GoalDetailAssociations.Project) {
        do {
            guard let actionRevision, let linkPlanRevision, !readOnly else { throw GoalArchivePolicy.stale }
            try GoalDetailAssociations.toggle(project, goalID: goal.id, goals: goalStore, plans: planStore,
                goalRevision: actionRevision, planRevision: linkPlanRevision, omniEnabled: model.omniEnabled,
                mounted: Set(model.shelves.map(\.id)))
            self.actionRevision = goalStore.generation
            linkError = nil
        } catch { linkError = error.localizedDescription }
    }

    @ViewBuilder private var projectChoices: some View {
        if let projects = try? GoalDetailAssociations.projects(in: planStore, goal: goal,
                omniEnabled: model.omniEnabled, mounted: Set(model.shelves.map(\.id))) {
            let query = taskQuery.clean
            let matches = projects.filter { query.isEmpty || $0.label.localizedStandardContains(query) }
            if matches.isEmpty { Text("当前范围内没有匹配的项目。").foregroundStyle(Ink.secondary) }
            ForEach(matches) { project in
                HStack {
                    Text(verbatim: project.label).lineLimit(2)
                    Spacer()
                    Button(project.linked ? "解除项目关联" : "关联项目") { toggleProject(project) }
                        .disabled(!project.linked && goal.status != .active)
                }
                .padding(MistLayout.gap)
            }
        } else {
            Text("当前无法核对项目，请刷新计划后重试。").foregroundStyle(Ink.secondary)
        }
    }

    private var taskChoices: some View {
        let links = goalStore.links(for: cycle.id).filter { $0.goalID == goal.id }
        let alreadyLinked = Set(links.map { Instance($0) })
        let preferred = Set(goal.linkedProjectIDs)
        let query = taskQuery.clean
        let candidates = visibleTasks.filter {
            $0.status.countsAsWork && !alreadyLinked.contains(Instance($0))
                && (query.isEmpty || $0.title.localizedStandardContains(query)
                    || $0.project?.fullName.localizedStandardContains(query) == true)
        }.sorted {
            ($0.project.map { preferred.contains($0.id) } ?? false) &&
            !($1.project.map { preferred.contains($0.id) } ?? false)
        }
        return Group {
            if candidates.isEmpty { Text("当前范围内没有可关联的任务。").foregroundStyle(Ink.secondary) }
            ForEach(candidates) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: item.title).lineLimit(1)
                        Text(item.project?.fullName ?? item.origin.label).font(.caption2).foregroundStyle(Ink.secondary)
                    }
                    Spacer()
                    Button("关联为主归属") { link(item, primary: true) }.font(.caption)
                    Button("关联贡献") { link(item, primary: false) }.font(.caption)
                }
                .padding(MistLayout.gap)
            }
        }
    }

    private var linkExistingTaskSheet: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Picker("关联到目标", selection: $showProjectChoices) {
                Text("已有任务").tag(false)
                Text("项目").tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: showProjectChoices) { _, _ in taskQuery = "" }
            Text(showProjectChoices
                ? "关联项目后，项目内的任务优先列为候选。关联或解除项目不会改变已有任务归属和承诺。"
                : "同一任务可为多个目标贡献，只有一个主要目标归集工时。")
                .font(.caption).foregroundStyle(Ink.secondary)
            TextField("搜索任务名称或项目", text: $taskQuery).textFieldStyle(.roundedBorder)
            if let linkError { Text(linkError).font(.caption).foregroundStyle(.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.compact) {
                    if showProjectChoices { projectChoices } else { taskChoices }
                }
            }
            HStack {
                Spacer()
                Button("关闭") { showLinkTask = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 520, height: 420)
        .mistSheet().foregroundStyle(Ink.primary)
    }
}
