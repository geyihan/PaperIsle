import SwiftUI
import Combine
import IsleCore
import IslePlanning

/// Cycle Roadmap matrix: weeks horizontally × goals/milestones/actions vertically,
/// with keyboard-accessible week moving, weekly capacity readout, and navigation
/// to Week Time Grid & Gantt chart (Section 07 / C01 / C02).
struct GoalRoadmapView: View {
    private enum Layout {
        static let weekPickerWidth: CGFloat = 190
        static let capacityColumnWidth: CGFloat = 134
        static let noteHeight: CGFloat = 96
        static let labelWidth: CGFloat = 220
        static let labelInset: CGFloat = 8
        static let weekWidth: CGFloat = 170
        static let cellHeight: CGFloat = 62
        static let itemRadius: CGFloat = 4
        static let titleLines = 2
    }

    private enum Copy {
        static let addAction = "添加任务"
        static let linkInDetail = "去详情关联"
        static let openGoalHelp = "查看目标详情"
        static func savedAction(_ title: String, week: Int) -> String {
            title.isEmpty ? "已添加第 \(week) 周任务" : "已添加第 \(week) 周任务：\(title)"
        }
    }

    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let cycle: GoalCycle
    let execWeeks: [GoalWeekWindow]
    @Binding var currentWeekIndex: Int
    let openTask: (PlanItem) -> Void
    let openWeekGrid: (Date) -> Void
    let openGantt: () -> Void
    let onOpenCommitSheet: (GoalWeekWindow) -> Void
    let onOpenGoal: (UUID, Int) -> Void

    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var refresh = UUID()
    @UIState private var capacity: Load?
    private struct Request: Equatable, Sendable {
        let cycleID: UUID
        let selected: GoalWeekWindow
        let plans: UUID
        let goals: UUID
        let enabled: Bool
        let settings: CalendarBusyFeed.Settings
        let readable: Bool
        let omni: Bool
        let mounted: Set<UUID>
        let refresh: UUID
    }

    private struct Load: Sendable {
        let request: Request
        let summary: GoalWeekCapacitySummary?
        let issue: String?
    }

    private var request: Request? {
        guard let selected = execWeeks.first(where: { $0.index == currentWeekIndex }),
              planStore.issue == nil, goalStore.issue == nil else { return nil }
        return Request(cycleID: cycle.id, selected: selected,
                       plans: planStore.generation, goals: goalStore.generation,
                       enabled: includeCalendar, settings: CalendarBusyFeed.settings(),
                       readable: includeCalendar && CalendarBusyFeed.readable,
                       omni: model.omniEnabled, mounted: Set(model.shelves.map(\.id)), refresh: refresh)
    }
    private struct ActionRoute: Identifiable {
        let id = UUID()
        let goal: GoalItem
        let weekIndex: Int
    }

    @UIState private var feedback: String?
    @UIState private var actionRoute: ActionRoute?

    init(
        model: Workspace,
        goalStore: GoalStore,
        planStore: PlanStore,
        cycle: GoalCycle,
        execWeeks: [GoalWeekWindow],
        currentWeekIndex: Binding<Int>,
        openTask: @escaping (PlanItem) -> Void,
        openWeekGrid: @escaping (Date) -> Void,
        openGantt: @escaping () -> Void,
        onOpenCommitSheet: @escaping (GoalWeekWindow) -> Void,
        onOpenGoal: @escaping (UUID, Int) -> Void
    ) {
        self.model = model
        self.goalStore = goalStore
        self.planStore = planStore
        self.cycle = cycle
        self.execWeeks = execWeeks
        _currentWeekIndex = currentWeekIndex
        self.openTask = openTask
        self.openWeekGrid = openWeekGrid
        self.openGantt = openGantt
        self.onOpenCommitSheet = onOpenCommitSheet
        self.onOpenGoal = onOpenGoal
    }

    private func refreshCapacity(_ input: Request?) async {
        guard let input else { capacity = nil; return }
        let rows = goalStore.links(for: input.cycleID).filter {
            $0.candidateWeekIndex == input.selected.index &&
                ($0.sourceDocumentKey.map { input.mounted.contains($0.library) } ?? true)
        }
        let plans = planStore.items
        let catalog = input.omni ? planStore.catalog : nil
        let dependencies = planStore.dependencies
        let preferences = planStore.preferences
        let now = goalStore.clock()
        let worker = Task.detached(priority: .userInitiated) { () -> Load in
            do {
                try Task.checkCancellation()
                guard GoalConfirmationStamp.matchesDeviceWeek(input.selected, in: .current) else {
                    throw GoalConfirmationStamp.mismatchedWeek
                }
                let scope = try preferences.workScope.resolve(catalog: catalog)
                guard !scope.unavailable else { throw PlanWorkScope.unavailable }
                let visible = plans.filter { !$0.missing && GoalTaskAccess.allows(
                    $0, scope: scope, omniEnabled: input.omni, mountedLibraryIDs: input.mounted) }
                let byExecution = Dictionary(grouping: visible, by: GoalExecutionKey.init)
                let pairs = rows.compactMap { link -> (taskID: UUID, goalID: UUID)? in
                    guard let matches = byExecution[GoalExecutionKey(link.origin, link.reviewIdentity)],
                          matches.count == 1, let task = matches.first else { return nil }
                    return (task.id, link.goalID)
                }
                let range = DateInterval(start: input.selected.start, end: input.selected.endExclusive)
                let calendar = input.enabled ? GoalCalendarReadState(result: CalendarBusyFeed.query(range)) : .disabled
                try Task.checkCancellation()
                let result = try GoalCapacityEngine.evaluateWeek(
                    weekWindow: input.selected, goalActionTaskIDs: pairs, allItems: visible,
                    catalog: catalog, dependencies: dependencies, settings: preferences.effectiveCapacity,
                    calendarState: calendar, now: now)
                return Load(request: input, summary: result, issue: nil)
            } catch {
                return Load(request: input, summary: nil, issue: error.localizedDescription)
            }
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value },
                                                        onCancel: { worker.cancel() })
        guard !Task.isCancelled, input == request else { return }
        capacity = result
    }

    private func canConfirm(_ week: GoalWeekWindow) -> Bool {
        (try? GoalConfirmationStamp.capture(cycle: cycle, window: week, planStore: planStore,
                                             goalStore: goalStore, omniEnabled: model.omniEnabled,
                                             mounted: Set(model.shelves.map(\.id)))) != nil
    }

    private enum RoadmapCopy {
        static let scopeNetAvailable = "工作范围净可用"
        static let goalWeeklyBudget = "目标每周预算"
        static let budgetShortfall = "工作范围净可用时间少"
        static let budgetMet = "工作范围净可用时间满足预期"
        static let budgetIncomplete = "日历信息不完整，暂不比较"
        static let rescheduleTitle = "已移动候选周"
        static let openToReschedule = "打开任务调整排期"
        static let moveCandidateOnly = "仅移动候选周"
        static let moveMenuLabel = "移动行动候选周"
        static let moveUnassigned = "移回未定周"
        static let movedUnassigned = "已将行动移回未定周（排期、截止与承诺未变）。"
        static func unassigned(_ count: Int) -> String { "未定周任务（\(count)）" }
        static func moveToWeek(_ week: Int) -> String { "移到第 \(week) 周" }
        static func movedToWeek(_ week: Int) -> String { "已将候选周调至第 \(week) 周（排期、截止与承诺未变）。" }
        static func rescheduleMessage(_ title: String, week: Int?) -> String {
            let dest = week.map { "已调至第 \($0) 周" } ?? "已移回未定周"
            return "“\(title)”候选周\(dest)，排期、截止和承诺未变。是否打开任务调整排期？"
        }
    }

    private struct ReschedulePrompt: Identifiable {
        let task: PlanItem
        let targetWeek: Int?
        var id: UUID { task.id }
    }

    @UIState private var reschedulePrompt: ReschedulePrompt?

    private func canEdit(_ goal: GoalItem) -> Bool {
        guard goal.status == .active, goalStore.issue == nil, planStore.issue == nil else { return false }
        switch cycle.effectiveStatus(at: goalStore.clock()) {
        case .draft, .scheduled, .active: return true
        default: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            capacityHeader
            if let feedback {
                Text(feedback).font(.caption).foregroundStyle(Ink.accent)
                    .padding(.horizontal, PlannerLayout.margin)
            }
            Divider()
            roadmapMatrix
        }
        .background(Ink.paper)
        .task(id: request) { await refreshCapacity(request) }
        .onReceive(CalendarBusyFeed.changes) { _ in refresh = UUID() }
        .sheet(item: $actionRoute) { route in
            GoalActionCreationSheet(
                model: model,
                cycle: cycle,
                goal: route.goal,
                weekIndex: route.weekIndex,
                onSaved: { (item: PlanItem, message: String?) in
                    actionRoute = nil
                    let text = message?.trimmingCharacters(in: .whitespacesAndNewlines)
                    feedback = (text?.isEmpty == false) ? text : Copy.savedAction(item.title, week: route.weekIndex)
                }
            )
        }
        .alert(item: $reschedulePrompt) { prompt in
            Alert(
                title: Text(RoadmapCopy.rescheduleTitle),
                message: Text(RoadmapCopy.rescheduleMessage(prompt.task.title, week: prompt.targetWeek)),
                primaryButton: .default(Text(RoadmapCopy.openToReschedule)) { reveal(prompt.task) },
                secondaryButton: .cancel(Text(RoadmapCopy.moveCandidateOnly))
            )
        }
    }

    private var capacityHeader: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text("周期规划与周容量核对").font(.headline)
                Picker("核对周次", selection: $currentWeekIndex) {
                    ForEach(execWeeks) { win in
                        Text("第 \(win.index) 周（\(win.weekKey)）").tag(win.index)
                    }
                }
                .labelsHidden().frame(width: Layout.weekPickerWidth)
                Spacer()
                if let win = request?.selected {
                    Button("确认所选周承诺…") { onOpenCommitSheet(win) }.font(.caption)
                        .disabled(!canConfirm(win))
                    Button("在周时间网格排期") { openWeekGrid(win.start) }.font(.caption)
                        .disabled(!GoalConfirmationStamp.matchesDeviceWeek(win, in: .current))
                }
                Button("查看甘特图") { openGantt() }.font(.caption)
            }
            if let cap = capacity?.summary, capacity?.request == request {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.capacityColumnWidth),
                                             spacing: MistLayout.gap, alignment: .leading)],
                          alignment: .leading, spacing: MistLayout.gap) {
                    metricChip(RoadmapCopy.scopeNetAvailable, PlanTimeModel.formatHours(cap.availableMinutes))
                    metricChip("范围内安排（含筛选外）", PlanTimeModel.formatHours(cap.existingScheduledMinutes))
                    metricChip("待排目标行动", PlanTimeModel.formatHours(cap.uncoveredGoalActionMinutes))
                    metricChip(
                        cap.shortfallMinutes > 0 ? "容量缺口" : "落位后余量",
                        cap.shortfallMinutes > 0 ? "-\(PlanTimeModel.formatHours(cap.shortfallMinutes))" : PlanTimeModel.formatHours(cap.remainingAfterGoalActionsMinutes),
                        warning: cap.shortfallMinutes > 0
                    )
                    if !cap.unestimatedActionTaskIDs.isEmpty {
                        metricChip("未估时项", "\(cap.unestimatedActionTaskIDs.count) 项（单列）", warning: true)
                    }
                    if !cap.blockedActionTaskIDs.isEmpty {
                        metricChip("等待前置", "\(cap.blockedActionTaskIDs.count) 项", warning: true)
                    }
                    if cap.mode == .count {
                        metricChip("按件计数", "\(cap.countModeScheduledCount)/\(cap.countModeCapacityLimit) 件")
                    }
                }
                Text(cap.calendarScopeNotice)
                    .font(.caption2)
                    .foregroundStyle(cap.slotRecommendationsPaused ? PlanCalendarLayout.amber : Ink.secondary)
                resourceComparison(cap)
            } else if let issue = capacity?.issue, capacity?.request == request {
                Text(issue).font(.caption).foregroundStyle(PlanCalendarLayout.amber)
            } else if request != nil {
                ProgressView("核对周容量").controlSize(.small)
            } else {
                Text(GoalCyclePolicy.restrictedSummaryNotice).font(.caption).foregroundStyle(PlanCalendarLayout.amber)
            }
        }
        .padding(.horizontal, PlannerLayout.margin).padding(.top, MistLayout.gap)
    }

    @ViewBuilder
    private func resourceComparison(_ cap: GoalWeekCapacitySummary) -> some View {
        let assumptions = cycle.resourceAssumptions
        if let budget = assumptions.weeklyBudgetMinutes {
            let label = "\(RoadmapCopy.goalWeeklyBudget) \(PlanTimeModel.formatMinutes(budget))"
            if let deficit = cap.budgetDeficit(for: budget) {
                let comparison = deficit > .zero
                    ? "\(RoadmapCopy.budgetShortfall) \(PlanTimeModel.formatMinutes(deficit))"
                    : RoadmapCopy.budgetMet
                Text("\(label) · \(comparison)").font(.caption)
                    .foregroundStyle(deficit > .zero ? PlanCalendarLayout.amber : Ink.secondary)
            } else {
                Text("\(label) · \(RoadmapCopy.budgetIncomplete)").font(.caption).foregroundStyle(Ink.secondary)
            }
        }
        if !assumptions.excludedTimeNote.isEmpty || !assumptions.primaryRiskNote.isEmpty {
            DisclosureGroup("排除时间与风险备注（不自动扣减容量）") {
                ScrollView {
                    VStack(alignment: .leading) {
                        if !assumptions.excludedTimeNote.isEmpty { Text("排除时间　\(assumptions.excludedTimeNote)") }
                        if !assumptions.primaryRiskNote.isEmpty { Text("主要风险　\(assumptions.primaryRiskNote)") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .frame(maxHeight: Layout.noteHeight)
            }
            .font(.caption)
        }
    }

    private func metricChip(_ label: String, _ value: String, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            Text(label).font(.caption2).foregroundStyle(Ink.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit()
                .foregroundStyle(warning ? PlanCalendarLayout.amber : Ink.primary)
        }
        .padding(.horizontal, MistLayout.interval).padding(.vertical, MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private var roadmapMatrix: some View {
        let cycleGoals = goalStore.goals(in: cycle.id)
        let visible = GoalTaskAccess.visibleItems(model: model, store: planStore)
        let matches = Dictionary(grouping: visible, by: GoalExecutionKey.init)
        let byExecution = matches.compactMapValues { $0.count == 1 ? $0.first : nil }
        let mounted = Set(model.shelves.map(\.id))
        let links = goalStore.links(for: cycle.id).filter { link in
            (link.sourceDocumentKey.map { mounted.contains($0.library) } ?? true) &&
            byExecution[GoalExecutionKey(link.origin, link.reviewIdentity)] != nil
        }
        let commitments = goalStore.commitments(in: cycle.id).filter {
            byExecution[GoalExecutionKey($0.origin, $0.reviewIdentity)] != nil
        }
        let linked = Dictionary(grouping: links, by: \.goalID)
        let confirmed = Dictionary(grouping: commitments, by: \.goalID)
        let now = goalStore.clock()

        return ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                // Header row with sticky-width left column + week columns
                HStack(spacing: MistLayout.gap) {
                    Text("目标 / 里程碑 / 行动")
                        .font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
                        .frame(width: Layout.labelWidth, alignment: .leading)
                    ForEach(execWeeks) { win in
                        VStack(alignment: .leading, spacing: MistLayout.compact) {
                            HStack(spacing: MistLayout.verticalInset) {
                                Text("第 \(win.index) 周").font(.caption.weight(win.index == currentWeekIndex ? .bold : .semibold))
                                if win.contains(now) {
                                    Text("本周").font(.caption2).foregroundStyle(Ink.accent)
                                }
                            }
                            Text(win.weekKey).font(.caption2.monospacedDigit()).foregroundStyle(Ink.secondary)
                        }
                        .frame(width: Layout.weekWidth, alignment: .leading)
                        .padding(MistLayout.gap)
                        .background(win.index == currentWeekIndex ? Ink.selected : Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    }
                }

                // Goal rows
                ForEach(cycleGoals) { goal in
                    roadmapGoalRow(goal: goal, links: linked[goal.id] ?? [], commitments: confirmed[goal.id] ?? [],
                                   byExecution: byExecution)
                }
            }
            .padding(PlannerLayout.margin)
        }
    }

    private func roadmapGoalRow(goal: GoalItem, links: [GoalTaskLink], commitments: [GoalWeekCommitment],
                                byExecution: [GoalExecutionKey: PlanItem]) -> some View {
        let rows = Dictionary(grouping: links, by: \.candidateWeekIndex)
        let frozen = Dictionary(grouping: commitments, by: \.weekIndex)
        return HStack(alignment: .top, spacing: MistLayout.gap) {
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                Button {
                    onOpenGoal(goal.id, currentWeekIndex)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: MistLayout.compact) {
                        Text(verbatim: goal.title)
                            .font(.callout.weight(.semibold))
                            .lineLimit(Layout.titleLines)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(Ink.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Ink.accent)
                .help(Copy.openGoalHelp)
                Text("截止第 \(goal.targetWeek) 周 · \(goal.status == .active ? cycle.effectiveStatus(at: goalStore.clock()).label : goal.status.label)")
                    .font(.caption2).foregroundStyle(Ink.secondary)
                let unassigned = (rows[nil] ?? []).filter {
                    byExecution[GoalExecutionKey($0.origin, $0.reviewIdentity)] != nil
                }
                if !unassigned.isEmpty {
                    DisclosureGroup(RoadmapCopy.unassigned(unassigned.count)) {
                        VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                            ForEach(unassigned) { link in
                                if let task = byExecution[GoalExecutionKey(link.origin, link.reviewIdentity)] {
                                    roadmapLinkRow(link: link, task: task, isCommitted: false, canMove: canEdit(goal))
                                }
                            }
                        }
                    }
                    .font(.caption2)
                }
            }
            .frame(width: Layout.labelWidth, alignment: .leading)
            .padding(Layout.labelInset)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))

            ForEach(execWeeks) { win in
                roadmapCell(goal: goal, win: win, links: rows[win.index] ?? [],
                            commitments: frozen[win.index] ?? [], byExecution: byExecution)
            }
        }
    }

    private func roadmapCell(
        goal: GoalItem,
        win: GoalWeekWindow,
        links: [GoalTaskLink],
        commitments: [GoalWeekCommitment],
        byExecution: [GoalExecutionKey: PlanItem]
    ) -> some View {
        let ms = goal.milestones.filter { $0.weekIndex == win.index }
        let candidates = Set(links.map { GoalExecutionKey($0.origin, $0.reviewIdentity) })
        let original = commitments.filter { !candidates.contains(GoalExecutionKey($0.origin, $0.reviewIdentity)) }
        let confirmed = Set(commitments.map { GoalExecutionKey($0.origin, $0.reviewIdentity) })
        let editable = canEdit(goal)
        return VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
            ForEach(ms) { m in
                Label(m.title, systemImage: "flag.fill")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(m.verdict == .passed ? Ink.completion : PlanCalendarLayout.amber)
                    .lineLimit(Layout.titleLines)
            }
            ForEach(original) { item in
                if let task = byExecution[GoalExecutionKey(item.origin, item.reviewIdentity)] {
                    Button {
                        reveal(task)
                    } label: {
                        Label("原承诺 · \(task.title)", systemImage: "checkmark.seal.fill")
                            .font(.caption2).foregroundStyle(Ink.accent).lineLimit(Layout.titleLines)
                    }
                    .buttonStyle(.plain)
                }
            }
            ForEach(links) { link in
                let key = GoalExecutionKey(link.origin, link.reviewIdentity)
                if let task = byExecution[key] {
                    roadmapLinkRow(link: link, task: task, isCommitted: confirmed.contains(key), canMove: editable)
                }
            }
            HStack(spacing: MistLayout.compact) {
                Button(Copy.addAction) {
                    guard editable else { return }
                    currentWeekIndex = win.index
                    actionRoute = ActionRoute(goal: goal, weekIndex: win.index)
                }
                Button(Copy.linkInDetail) {
                    guard editable else { return }
                    onOpenGoal(goal.id, win.index)
                }
            }
            .font(.caption)
            .controlSize(.small)
            .lineLimit(1)
            .disabled(!editable)
        }
        .frame(minWidth: Layout.weekWidth, maxWidth: Layout.weekWidth, minHeight: Layout.cellHeight, alignment: .topLeading)
        .padding(MistLayout.gap)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func reveal(_ task: PlanItem) {
        let identity = GoalExecutionKey(task)
        if let live = GoalTaskAccess.visibleItems(model: model, store: planStore).first(where: {
            $0.id == task.id && GoalExecutionKey($0) == identity
        }) { openTask(live) }
    }

    private func roadmapLinkRow(link: GoalTaskLink, task: PlanItem, isCommitted: Bool, canMove: Bool) -> some View {
        return HStack(spacing: MistLayout.verticalInset) {
            if isCommitted {
                Image(systemName: "checkmark.seal.fill").font(.caption2).foregroundStyle(Ink.accent)
                    .help("已确认为该周承诺")
            }
            Button {
                reveal(task)
            } label: {
                Text(verbatim: task.title).font(.caption2).lineLimit(1)
            }
            .buttonStyle(.plain)
            Spacer(minLength: MistLayout.compact)
            Menu {
                ForEach(execWeeks) { win in
                    Button(RoadmapCopy.moveToWeek(win.index)) {
                        moveLink(link.id, toWeek: win.index)
                    }
                }
                Divider()
                Button(RoadmapCopy.moveUnassigned) {
                    moveLink(link.id, toWeek: nil)
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right").font(.caption2)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel(RoadmapCopy.moveMenuLabel)
            .disabled(!canMove)
        }
        .padding(MistLayout.verticalInset)
        .background(Ink.paper, in: RoundedRectangle(cornerRadius: Layout.itemRadius))
    }

    private func moveLink(_ linkID: UUID, toWeek targetWk: Int?) {
        do {
            guard let link = goalStore.links(for: cycle.id).first(where: { $0.id == linkID }),
                  let goal = goalStore.goals(in: cycle.id).first(where: { $0.id == link.goalID }),
                  canEdit(goal) else { throw PlanWorkScope.stale }
            if let targetWk, !execWeeks.contains(where: { $0.index == targetWk }) {
                throw PlanWorkScope.stale
            }
            let mounted = Set(model.shelves.map(\.id))
            guard link.sourceDocumentKey.map({ mounted.contains($0.library) }) ?? true else {
                throw PlanWorkScope.stale
            }
            let key = GoalExecutionKey(link.origin, link.reviewIdentity)
            let matches = GoalTaskAccess.visibleItems(model: model, store: planStore).filter {
                GoalExecutionKey($0) == key
            }
            guard matches.count == 1, let task = matches.first else {
                throw PlanWorkScope.stale
            }
            try goalStore.setCandidateWeek(linkID: linkID, weekIndex: targetWk)
            feedback = targetWk.map(RoadmapCopy.movedToWeek) ?? RoadmapCopy.movedUnassigned
            if task.planned != nil {
                reschedulePrompt = ReschedulePrompt(task: task, targetWeek: targetWk)
            }
        } catch {
            feedback = error.localizedDescription
        }
    }
}
