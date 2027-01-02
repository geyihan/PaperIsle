import AppKit
import SwiftUI
import IsleCore
import OSLog
import IslePlanning

/// Persists in-memory navigation position for the Goals workspace across view
/// switches so returning preserves cycle, week index, sub-tab, and filter (Section 02 / C10).
@MainActor
final class GoalsNavigationState: ObservableObject {
    @Published var selectedCycleID: UUID?
    @Published var activeTab: GoalsUI.SubTab = .overview
    @Published var selectedWeekIndex: Int?
    @Published var selectedGoalID: UUID?
    @Published var filterDomain: String?
    @Published var topGoalID: UUID?

    func select(_ cycle: UUID?, week: Int? = nil, tab: GoalsUI.SubTab = .overview) {
        selectedCycleID = cycle
        selectedGoalID = nil
        topGoalID = nil
        filterDomain = nil
        selectedWeekIndex = week
        activeTab = tab
    }

    func openFromCalendar(cycleID: UUID, week: Int) {
        guard selectedCycleID == cycleID else {
            select(cycleID, week: week)
            return
        }
        selectedWeekIndex = week
        if activeTab == .history { activeTab = .overview }
    }

    /// A grid date denotes a civil Monday in the viewer's time zone. Leave
    /// evidence and commitment instants in the original cycle time zone.
    static func gridMonday(for date: Date, cycle: GoalCycle, zone: TimeZone = .current) throws -> Date {
        let cycleZone = try GoalCyclePolicy.validateTimeZone(cycle.timeZoneID)
        let key = try GoalCycleCalendar.mondayKey(containing: date, in: cycleZone)
        return try GoalCycleCalendar.decodeMonday(key, in: zone)
    }

    /// A nil selection follows the cycle clock. A manual choice remains fixed
    /// while navigating to a task or calendar and back.
    func displayWeek(in windows: [GoalWeekWindow], cycle: GoalCycle, now: Date) -> Int {
        let first = windows.first?.index ?? GoalCyclePolicy.executionWeeksRange.lowerBound
        if let selectedWeekIndex {
            return min(max(first, selectedWeekIndex), windows.last?.index ?? first)
        }
        if let end = cycle.endedEarlyAt { return windows.last(where: { $0.start < end })?.index ?? first }
        return windows.last(where: { $0.start <= now })?.index ?? first
    }
}

/// Top-level native Goals view embedded inside `PlanCenter`.
struct GoalsCenterView: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    @ObservedObject var nav: GoalsNavigationState
    let compact: Bool
    let openTask: (PlanItem) -> Void
    let openWeekGrid: (Date) -> Void
    let openGantt: () -> Void
    let openDocument: (EntryKey) -> Void

    @UIState private var showCreateCycle = false
    @UIState private var editingCycle: GoalCycle?
    @UIState private var endingCycle: GoalCycle?
    @UIState private var showCreateGoal = false
    @UIState private var commitSheetWeek: GoalWeekWindow?
    @UIState private var outlineTargetGoal: GoalItem?
    @UIState private var feedback: String?
    @UIState private var errorMessage: String?
    @UIState private var clockRevision = UUID()
    @UIState private var overview: GoalOverviewSnapshot?
    @UIState private var failedOverview: GoalOverviewSnapshot.Key?
    @UIState private var discardDraft: GoalCycle?
    @UIState private var dismissedRecovery: String?

    private var activeCycle: GoalCycle? {
        if let id = nav.selectedCycleID, let hit = goalStore.cycles.first(where: { $0.id == id }) {
            return hit
        }
        return goalStore.activeCycle ?? goalStore.scheduledCycles.first ?? goalStore.draftCycles.first ?? goalStore.historicalCycles.first
    }

    var body: some View {
        VStack(spacing: .zero) {
            if let notice = goalStore.taskRecoveryNotice, notice != dismissedRecovery {
                HStack(spacing: MistLayout.gap) {
                    Label(notice, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                    Spacer()
                    Button("关闭") { dismissedRecovery = notice }
                        .buttonStyle(.plain).accessibilityLabel("关闭任务恢复提示")
                }
                .padding(.horizontal, PlannerLayout.margin).padding(.vertical, MistLayout.gap)
            }
            if let issue = goalStore.issue {
                VStack(spacing: MistLayout.interval) {
                    BlankState(symbol: "exclamationmark.triangle", title: "目标归档暂不可用", detail: issue)
                    Button("重新载入目标归档") { goalStore.reload() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if goalStore.cycles.isEmpty {
                firstRunWelcome
            } else if let cycle = activeCycle {
                cycleWorkspace(cycle)
            }
        }
        .background(Ink.paper)
        .onChange(of: goalStore.taskRecoveryNotice) { _, _ in dismissedRecovery = nil }
        .onReceive(CalendarBusyFeed.changes) { _ in clockRevision = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clockRevision = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            clockRevision = UUID()
        }
        .alert("放弃这个周期草稿？", isPresented: Binding(
            get: { discardDraft != nil }, set: { if !$0 { discardDraft = nil } }
        ), presenting: discardDraft) { draft in
            Button("取消", role: .cancel) {}
            Button("放弃草稿", role: .destructive) {
                do {
                    try goalStore.deleteDraftCycle(draft.id)
                    nav.select(nil)
                } catch { errorMessage = error.localizedDescription }
            }
        } message: { draft in
            Text("将删除草稿「\(draft.title)」及其中的目标。原任务和项目会保留。")
        }
        .sheet(isPresented: $showCreateCycle) {
            GoalCycleEditorSheet(goalStore: goalStore) { created in
                nav.select(created.id)
                feedback = "已保存周期草稿「\(created.title)」。"
            }
        }
        .sheet(item: $editingCycle) { cycle in
            GoalCycleEditorSheet(goalStore: goalStore, existing: cycle) { updated in
                nav.selectedCycleID = updated.id
                feedback = "已更新周期「\(updated.title)」。"
            }
        }
        .sheet(item: $endingCycle) { cycle in
            GoalCycleEarlyEndSheet(goalStore: goalStore, cycle: cycle)
        }
    }

    // MARK: - First Run (Section 02: Create / 12-Week Template / Continue from History)

    private var firstRunWelcome: some View {
        VStack(spacing: MistLayout.interval) {
            Spacer()
            Image(systemName: GoalsUI.icon).font(.system(size: 40)).foregroundStyle(Ink.accent)
            Text("计划中心 · 原生目标管理").font(.title2.weight(.semibold))
            Text("选定周期长度，写清可核验目标，把少量已有任务确认为本周承诺。已有排期与历史任务保持原样。")
                .font(.callout).foregroundStyle(Ink.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            let layout = compact ? AnyLayout(VStackLayout(spacing: MistLayout.interval)) : AnyLayout(HStackLayout(spacing: MistLayout.interval))
            layout {
                Button(GoalsUI.createCycle) { showCreateCycle = true }
                    .mistPrimaryAction()
                Button(GoalsUI.useTwelveWeekTemplate) {
                    do {
                        let created = try goalStore.createTwelveWeekTemplateDraft()
                        nav.select(created.cycle.id)
                        feedback = "已用 12 周模板创建草稿，请编辑首个目标后启用。"
                    } catch { errorMessage = error.localizedDescription }
                }
                Button(GoalsUI.continueFromHistory) {
                    nav.activeTab = .history
                }
                .disabled(goalStore.historicalCycles.isEmpty)
                .help(goalStore.historicalCycles.isEmpty ? GoalsUI.noHistoryExplanation : "从已归档周期继承目标与未完成任务")
            }
            if goalStore.historicalCycles.isEmpty {
                Text("「从历史继续」暂不可用：\(GoalsUI.noHistoryExplanation)")
                    .font(.caption).foregroundStyle(Ink.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
            if let errorMessage { Text(errorMessage).font(.caption).foregroundStyle(.red) }
            Spacer()
        }
        .padding(PlannerLayout.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Cycle Workspace

    private func cycleWorkspace(_ cycle: GoalCycle) -> some View {
        let windows = (try? GoalCycleCalendar.windows(for: cycle)) ?? []
        let execWeeks = windows.filter { !$0.isReviewWeek }
        let now = goalStore.clock()
        let clampedWeek = nav.displayWeek(in: execWeeks, cycle: cycle, now: now)
        let zoneCmp = try? GoalCycleCalendar.compareZones(cycle: cycle, at: now, currentZone: .current)
        let nextBoundary = execWeeks.lazy.flatMap { [$0.start, $0.endExclusive] }.first { $0 > now }
        let refresh = GoalClockBoundary(instant: nextBoundary, revision: clockRevision)

        return VStack(spacing: .zero) {
            topBar(cycle: cycle, execWeeks: execWeeks, currentWeek: clampedWeek, now: now)
            Divider()
            if let zoneCmp, zoneCmp.differs {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: "globe").foregroundStyle(PlanCalendarLayout.amber)
                    Text("周期时区（\(zoneCmp.cycleTimeZoneID)：\(zoneCmp.cycleDateLabel)）与当前设备时区（\(zoneCmp.currentTimeZoneID)：\(zoneCmp.currentDateLabel)）不一致，历史周界保持原时区不漂移。")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, PlannerLayout.margin).padding(.vertical, 6)
                .background(PlanCalendarLayout.amber.opacity(0.12))
            }
            if let feedback {
                HStack {
                    Text(feedback).font(.caption).foregroundStyle(Ink.accent)
                    Spacer()
                    Button("关闭") { self.feedback = nil }.font(.caption).buttonStyle(.plain)
                }
                .padding(.horizontal, PlannerLayout.margin).padding(.vertical, 4)
            }
            if let errorMessage {
                HStack {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                    Spacer()
                    Button("关闭") { self.errorMessage = nil }.font(.caption).buttonStyle(.plain)
                }
                .padding(.horizontal, PlannerLayout.margin).padding(.vertical, 4)
            }

            Group {
                if let goalID = nav.selectedGoalID,
                   let selectedGoal = goalStore.goals(in: cycle.id).first(where: { $0.id == goalID }) {
                    GoalDetailView(
                        model: model, goalStore: goalStore, planStore: planStore,
                        cycle: cycle, goal: selectedGoal, currentWeekIndex: clampedWeek,
                        onOpenTask: openTask,
                        onOpenDocument: openDocument,
                        onOpenOutlineBreakdown: { outlineTargetGoal = selectedGoal },
                        onBack: { nav.selectedGoalID = nil }
                    )
                } else {
                    switch nav.activeTab {
                    case .overview:
                        overviewTab(cycle: cycle, execWeeks: execWeeks, currentWeek: clampedWeek)
                    case .roadmap:
                        roadmapPlaceholderOrView(cycle: cycle, execWeeks: execWeeks, currentWeek: clampedWeek)
                    case .review:
                        reviewPlaceholderOrView(cycle: cycle, execWeeks: execWeeks, currentWeek: clampedWeek)
                    case .history:
                        historyTab
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if nav.selectedCycleID == nil { nav.selectedCycleID = cycle.id }
        }
        .task(id: refresh) {
            guard let instant = refresh.instant else { return }
            let delay = instant.timeIntervalSince(goalStore.clock())
            guard delay > 0 else { clockRevision = UUID(); return }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            clockRevision = UUID()
        }
        .sheet(isPresented: $showCreateGoal) {
            GoalEditorSheet(goalStore: goalStore, cycle: cycle) { created in
                feedback = "已添加目标「\(created.title)」。"
            }
        }
        .sheet(item: $commitSheetWeek) { win in
            GoalCommitmentSheet(
                model: model, planStore: planStore, goalStore: goalStore,
                cycle: cycle, weekWindow: win, omniEnabled: model.omniEnabled
            ) { r in
                if r.linkArtifactStatus == .succeeded && r.goalCommitmentCount > 0 {
                    feedback = "已确认第 \(win.index) 周目标承诺（新增 \(r.goalCommitmentCount) 项）。"
                } else if let err = r.errorMessage {
                    errorMessage = err
                }
            }
        }
        .sheet(item: $outlineTargetGoal) { goal in
            GoalOutlineBreakdownSheet(
                model: model, goalStore: goalStore, planStore: planStore,
                cycle: cycle, goal: goal, currentWeekIndex: clampedWeek
            ) { msg in feedback = msg }
        }
    }

    private struct GoalClockBoundary: Equatable {
        let instant: Date?
        let revision: UUID
    }

    private func topBar(cycle: GoalCycle, execWeeks: [GoalWeekWindow], currentWeek: Int, now: Date) -> some View {
        let state = cycle.effectiveStatus(at: now)
        let actualWeek = execWeeks.first { $0.contains(now) && state == .active }?.index
        let isCurrent = actualWeek == currentWeek
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: MistLayout.gap)) : AnyLayout(HStackLayout(spacing: MistLayout.gap))
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.gap) {
                Menu {
                    ForEach(goalStore.cycles) { item in
                        Button("\(item.title)（\(item.startWeekKey) · \(item.effectiveStatus(at: goalStore.clock()).label)）") {
                            nav.select(item.id)
                        }
                    }
                    Divider()
                    Button(GoalsUI.createCycle) { showCreateCycle = true }
                    Button(GoalsUI.useTwelveWeekTemplate) {
                        do {
                            let created = try goalStore.createTwelveWeekTemplateDraft()
                            nav.select(created.cycle.id)
                        } catch { errorMessage = error.localizedDescription }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: cycle.title).font(.headline).lineLimit(1).truncationMode(.tail)
                        Text("· \(state.label)").font(.caption).foregroundStyle(Ink.secondary)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                }
                .menuStyle(.borderlessButton).help(cycle.title)

                Text("\(isCurrent ? "本周" : "已选") · 第 \(currentWeek) / \(cycle.executionWeeks) 周")
                    .font(.callout.weight(.medium)).monospacedDigit()
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Ink.sheet, in: Capsule())

                if !compact && cycle.checkpointWeeks.contains(currentWeek) {
                    Label(isCurrent ? "本周需阶段验收" : "阶段验收周", systemImage: "flag.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(PlanCalendarLayout.amber)
                }

                Spacer()

                if state == .draft {
                    Button("启用周期") {
                        errorMessage = nil
                        do {
                            let activated = try goalStore.activateCycle(cycle.id)
                            feedback = "周期「\(activated.title)」已进入「\(activated.status.label)」。"
                        } catch { errorMessage = error.localizedDescription }
                    }
                    .mistPrimaryAction()
                }
                Menu("周期管理") {
                    Button("编辑周期…") { editingCycle = cycle }.disabled(state == .archived || state == .pendingReview)
                    Button("复制为新草稿") {
                        do {
                            let copy = try goalStore.duplicateDraftCycle(cycle.id)
                            nav.select(copy.id)
                            feedback = "已复制草稿「\(copy.title)」。"
                        } catch { errorMessage = error.localizedDescription }
                    }
                    if state == .draft {
                        Button("放弃草稿", role: .destructive) {
                            discardDraft = cycle
                        }
                    }
                    if state == .active || state == .scheduled {
                        Button("提前结束周期…") { endingCycle = cycle }
                    }
                }
                .fixedSize()
            }

            layout {
                Picker("目标视图", selection: $nav.activeTab) {
                    ForEach(GoalsUI.SubTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .onChange(of: nav.activeTab) { _, _ in nav.selectedGoalID = nil }

                if !compact { Spacer() }

                HStack(spacing: MistLayout.gap) {
                    if compact && cycle.checkpointWeeks.contains(currentWeek) {
                        Label("阶段验收周", systemImage: "flag.fill").font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                    }
                    if nav.selectedWeekIndex != nil, actualWeek != nil {
                        Button("回到本周") { nav.selectedWeekIndex = nil }.foregroundStyle(Ink.accent)
                    }
                    Button {
                        nav.selectedWeekIndex = max(1, currentWeek - 1)
                    } label: { Image(systemName: "chevron.left") }
                    .disabled(currentWeek <= 1)
                    .accessibilityLabel("上一周期周")
                    Text(execWeeks.indices.contains(currentWeek - 1) ? execWeeks[currentWeek - 1].weekKey : "")
                        .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                    Button {
                        nav.selectedWeekIndex = min(max(1, execWeeks.count), currentWeek + 1)
                    } label: { Image(systemName: "chevron.right") }
                    .disabled(currentWeek >= execWeeks.count)
                    .accessibilityLabel("下一周期周")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, PlannerLayout.margin).padding(.vertical, MistLayout.gap)
        .background(Ink.sheet)
    }

    private enum OverviewCopy {
        static let goalDetail = "目标详情"
        static let commitmentScope = "本栏列出已确认任务，里程碑见“目标详情”。"
        static let draftCommitment = "草稿周期启用后才能确认本周或下周承诺。"
    }

    @MainActor
    static func syncGridNavigation(for date: Date, cycle: GoalCycle, nav: GoalsNavigationState) -> Bool {
        guard let week = try? GoalCycleCalendar.windows(for: cycle).first(where: { !$0.isReviewWeek && $0.contains(date) }) else {
            return false
        }
        nav.selectedCycleID = cycle.id
        nav.selectedWeekIndex = week.index
        return true
    }

    private func showGrid(_ date: Date, cycle: GoalCycle) {
        do {
            let monday = try GoalsNavigationState.gridMonday(for: date, cycle: cycle)
            _ = Self.syncGridNavigation(for: date, cycle: cycle, nav: nav)
            openWeekGrid(monday)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Overview Tab (Section 02 Week-4 layout)

    private func overviewKey(_ cycle: GoalCycle, week: GoalWeekWindow) -> GoalOverviewSnapshot.Key {
        .init(week: .init(model: model, store: planStore, goalStore: goalStore, cycle: cycle, week: week),
              domain: nav.filterDomain, clockRevision: clockRevision)
    }

    private func loadOverview(_ key: GoalOverviewSnapshot.Key, cycle: GoalCycle) async {
        guard !Task.isCancelled, key == overviewKey(cycle, week: key.week.week) else { return }
        failedOverview = nil
        do {
            let result = try await GoalOverviewSnapshot.load(
                key: key, cycle: cycle, document: goalStore.document,
                items: planStore.items, preferences: planStore.preferences, catalog: planStore.catalog,
                now: goalStore.clock()
            )
            guard !Task.isCancelled, key == overviewKey(cycle, week: key.week.week) else { return }
            overview = result
        } catch {
            guard !Task.isCancelled, key == overviewKey(cycle, week: key.week.week) else { return }
            overview = nil
            failedOverview = key
            GoalArchivePolicy.log.warning("Goal overview unavailable. No stale values displayed.")
        }
    }

    @ViewBuilder
    private func overviewTab(cycle: GoalCycle, execWeeks: [GoalWeekWindow], currentWeek: Int) -> some View {
        if let week = execWeeks.first(where: { $0.index == currentWeek }) {
            let key = overviewKey(cycle, week: week)
            let result = overview?.key == key ? overview : nil
            overviewContent(cycle: cycle, week: week, result: result, failed: failedOverview == key)
                .task(id: key) { await loadOverview(key, cycle: cycle) }
        } else {
            Text("无法核对该周期的周界，请重新载入。")
        }
    }

    private func overviewContent(cycle: GoalCycle, week: GoalWeekWindow, result: GoalOverviewSnapshot?, failed: Bool) -> some View {
        let all = goalStore.goals(in: cycle.id)
        let domains = Set(all.map(\.domain).filter { !$0.isEmpty }).sorted()
        let cycleGoals = all.filter { nav.filterDomain == nil || nav.filterDomain == $0.domain }
        let state = cycle.effectiveStatus(at: goalStore.clock())
        return ScrollView {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                HStack {
                    Text(GoalsUI.cycleGoalLabel + "（\(cycleGoals.count)）").font(.headline)
                    Spacer()
                    Button("周时间网格") { showGrid(week.start, cycle: cycle) }.font(.caption)
                    if state != .archived && state != .pendingReview {
                        Button("新建目标…") { showCreateGoal = true }.font(.caption)
                    }
                }
                if !domains.isEmpty || nav.filterDomain != nil {
                    Menu {
                        Button("全部领域") { nav.filterDomain = nil }
                        ForEach(domains, id: \.self) { domain in
                            Button(domain) { nav.filterDomain = domain }
                        }
                    } label: {
                        Label(nav.filterDomain ?? "全部领域", systemImage: "line.3.horizontal.decrease.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .help("仅筛选目标列表，周承诺按整个周期核对")
                }
                if failed {
                    HStack {
                        Text(GoalCyclePolicy.restrictedSummaryNotice)
                        Button("重新核对") { clockRevision = UUID() }
                    }
                } else if result == nil {
                    ProgressView("核对本周成果与承诺…").controlSize(.small)
                }
                if cycleGoals.isEmpty {
                    BlankState(symbol: GoalsUI.icon, title: all.isEmpty ? "尚未定义周期目标" : "当前领域没有目标",
                               detail: all.isEmpty ? "启用周期前，请至少写清一个可核验目标及其验收条件。" : "选择其他领域或查看全部领域。")
                } else {
                    ForEach(cycleGoals) { goal in
                        let eval = result?.readout.evaluations[goal.id]
                        let reading = eval?.primary.primaryDisplay ?? (result == nil ? GoalCyclePolicy.uncommittedMark : GoalCyclePolicy.restrictedSummaryNotice)
                        Button { nav.selectedGoalID = goal.id } label: {
                            HStack(spacing: MistLayout.interval) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(verbatim: goal.title).font(.callout.weight(.semibold))
                                        if !goal.domain.isEmpty {
                                            Text(goal.domain).font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                                                .background(Ink.paper, in: Capsule())
                                        }
                                        if goal.status != .active {
                                            Text(goal.status.label).font(.caption2).foregroundStyle(PlanCalendarLayout.amber)
                                        }
                                    }
                                    if let eval {
                                        Text(eval.primary.detailDisplay).font(.caption).foregroundStyle(Ink.secondary)
                                        if let stage = eval.nextStageExpectation, let gap = stage.gapDescription {
                                            Text(gap).font(.caption).foregroundStyle(stage.isDueThisWeek || stage.isPastDue ? PlanCalendarLayout.amber : Ink.secondary)
                                        }
                                    }
                                }
                                Spacer()
                                VStack(alignment: .trailing, spacing: 4) {
                                    Text(reading)
                                        .font(.title3.weight(.semibold)).monospacedDigit()
                                    if let orig = eval?.originalPrimary {
                                        Text("原口径 \(orig.primaryDisplay)").font(.caption2).foregroundStyle(Ink.secondary)
                                    }
                                }
                                HStack(spacing: 4) {
                                    Text(OverviewCopy.goalDetail)
                                    Image(systemName: "chevron.right")
                                }
                                .font(.caption).foregroundStyle(Ink.secondary)
                            }
                            .padding(MistLayout.interval)
                            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(goal.title)，当前 \(reading)")
                    }
                }

                commitmentStrip(cycle: cycle, week: week, result: result)
            }
            .scrollTargetLayout()
            .padding(PlannerLayout.margin)
        }
        .scrollPosition(id: $nav.topGoalID)
    }

    private func commitmentStrip(cycle: GoalCycle, week: GoalWeekWindow, result: GoalOverviewSnapshot?) -> some View {
        let now = goalStore.clock()
        let state = cycle.effectiveStatus(at: now)
        let weekSummary = result?.readout.summary
        let actual = week.contains(now) && state == .active
        let eligible = (try? GoalConfirmationStamp.capture(
            cycle: cycle, window: week, planStore: planStore, goalStore: goalStore,
            omniEnabled: model.omniEnabled, mounted: Set(model.shelves.map(\.id))
        )) != nil
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text("\(actual ? GoalsUI.weekCommitmentLabel : "所选周承诺") · 第 \(week.index) 周").font(.headline)
                Spacer()
                if let summary = weekSummary, !summary.hasRestrictedItems, !summary.isSettled,
                   eligible {
                    Button(summary.items.isEmpty ? "确认承诺…" : "查看与调整…") { commitSheetWeek = week }.font(.caption)
                }
                if let summary = weekSummary, !summary.hasRestrictedItems {
                    Text(summary.state.fractionText).font(.headline.monospacedDigit())
                    let rate = summary.state.rateText
                    if rate != GoalCyclePolicy.uncommittedMark {
                        Text(rate).font(.callout).foregroundStyle(Ink.accent)
                    }
                }
            }
            Text(OverviewCopy.commitmentScope)
                .font(.caption).foregroundStyle(Ink.secondary)
            if state == .draft {
                Text(OverviewCopy.draftCommitment)
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            if let summary = weekSummary {
                if summary.hasRestrictedItems {
                    Label(GoalCyclePolicy.restrictedSummaryNotice, systemImage: "lock.shield")
                        .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                } else if summary.items.isEmpty {
                    Text("所选周尚未确认目标承诺。")
                        .font(.caption).foregroundStyle(Ink.secondary)
                } else {
                    ForEach(summary.items) { entry in
                        let liveTask = result?.readout.task(for: entry.commitment)
                        HStack {
                            Image(systemName: entry.verdict == .fulfilled ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(entry.verdict == .fulfilled ? Ink.completion : Ink.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: entry.verdict == .restricted ? "权限受限任务" : (liveTask?.title ?? "原任务已失联"))
                                    .font(.callout)
                                Text(entry.evidenceNote).font(.caption2).foregroundStyle(Ink.secondary)
                            }
                            Spacer()
                            Text(entry.verdict.label).font(.caption).foregroundStyle(Ink.secondary)
                            if let liveTask, entry.verdict != .restricted {
                                Button("打开任务") {
                                    guard result?.key == overviewKey(cycle, week: week),
                                          GoalTaskAccess.visibleItems(model: model, store: planStore).contains(liveTask) else {
                                        errorMessage = PlanWorkScope.stale.message
                                        return
                                    }
                                    openTask(liveTask)
                                }.font(.caption)
                            }
                        }
                        .padding(MistLayout.gap)
                        .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    }
                }
                if !summary.extraCompletedTaskIDs.isEmpty {
                    Text("所选周额外完成临时工作 \(summary.extraCompletedTaskIDs.count) 项（独立展示，不计入承诺分母）")
                        .font(.caption).foregroundStyle(Ink.secondary)
                }
            }
        }
        .padding(MistLayout.interval)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    @ViewBuilder
    private func roadmapPlaceholderOrView(cycle: GoalCycle, execWeeks: [GoalWeekWindow], currentWeek: Int) -> some View {
        GoalRoadmapView(
            model: model, goalStore: goalStore, planStore: planStore,
            cycle: cycle, execWeeks: execWeeks, currentWeekIndex: Binding(get: { currentWeek }, set: { nav.selectedWeekIndex = $0 }),
            openTask: openTask, openWeekGrid: { showGrid($0, cycle: cycle) }, openGantt: openGantt,
            onOpenCommitSheet: { commitSheetWeek = $0 },
            onOpenGoal: { goalID, week in
                nav.selectedWeekIndex = week
                nav.selectedGoalID = goalID
            }
        )
    }

    @ViewBuilder
    private func reviewPlaceholderOrView(cycle: GoalCycle, execWeeks: [GoalWeekWindow], currentWeek: Int) -> some View {
        GoalCycleReviewView(
            model: model,
            goalStore: goalStore,
            planStore: planStore,
            cycle: cycle,
            execWeeks: execWeeks,
            selectedWeekIndex: Binding(get: { currentWeek }, set: { nav.selectedWeekIndex = $0 }),
            openTask: openTask,
            openWeekGrid: { showGrid($0, cycle: cycle) },
            openDocument: openDocument,
            onSelectCycle: { newID in
                nav.select(newID)
            }
        )
    }

    private var historyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                Text("历史周期").font(.headline)
                if goalStore.historicalCycles.isEmpty {
                    BlankState(symbol: "clock.arrow.circlepath", title: "暂无历史周期", detail: GoalsUI.noHistoryExplanation)
                } else {
                    ForEach(goalStore.historicalCycles) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.title).font(.callout.weight(.semibold))
                                Text("\(item.startWeekKey) 起 · \(item.executionWeeks) 周 · \(item.effectiveStatus(at: goalStore.clock()).label)")
                                    .font(.caption).foregroundStyle(Ink.secondary)
                            }
                            Spacer()
                            Button("回看记录") {
                                nav.select(item.id, tab: .review)
                            }
                        }
                        .padding(MistLayout.interval)
                        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    }
                }
            }
            .padding(PlannerLayout.margin)
        }
    }
}
