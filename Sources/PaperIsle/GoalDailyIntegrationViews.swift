import SwiftUI
import IsleCore
import IslePlanning

/// Daily actions use the live occurrence, never a recycled remote task ID.
/// The immutable row is invalidated at the next store, permission or week change.
struct GoalDayRow: Identifiable, Sendable {
    let cycle: GoalCycle
    let week: GoalWeekWindow
    let commitment: GoalWeekCommitment
    let goal: GoalItem
    let item: PlanItem
    let remaining: PlanRemainder
    let decision: DayClosingDecision

    var id: UUID { commitment.id }
    var needsTime: Bool {
        guard !remaining.active else { return false }
        if let gap = remaining.gapMinutes { return gap > .zero }
        return item.planned == nil || remaining.futureMinutes == .zero
    }

    @MainActor
    static func current(model: Workspace, store: PlanStore, today: Date, goals: GoalStore) -> [Self] {
        let now = goals.clock()
        guard goals.issue == nil, goals.hasPersistedArchive,
              PlanPolicy.calendar.isDate(today, inSameDayAs: now),
              let cycle = goals.activeCycle, cycle.effectiveStatus(at: now) == .active,
              let windows = try? GoalCycleCalendar.windows(for: cycle),
              let week = windows.first(where: { !$0.isReviewWeek && $0.contains(now) }),
              goals.settlement(in: cycle.id, weekIndex: week.index) == nil else { return [] }
        let commitments = goals.commitments(in: cycle.id, weekIndex: week.index).filter(\.countsInDenominator)
        guard !commitments.isEmpty else { return [] }
        let visible = GoalTaskAccess.visibleItems(model: model, store: store)
        let byInstance = Dictionary(grouping: visible, by: \.reviewIdentity)
        let mounted = Set(model.shelves.map(\.id))
        let byGoal = Dictionary(goals.goals(in: cycle.id).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let settings = store.preferences.effectiveCapacity
        let catalog = model.omniEnabled ? store.catalog : nil
        var shown = Set<UUID>()
        return commitments.compactMap { c in
            guard c.status != .replaced, c.effectiveStart <= now, now < c.effectiveEnd,
                  c.stageDeliveries.allSatisfy({ evidence in
                      (evidence.sourceOrigin != .omniFocus || model.omniEnabled) &&
                      (evidence.documentKey.map { mounted.contains($0.library) } ?? true)
                  }),
                  let group = byInstance[c.reviewIdentity], group.count == 1, let task = group.first,
                  c.origin == GoalStore.sourceOrigin(for: task.origin),
                  c.remoteID == nil || c.remoteID == task.remoteID,
                  task.isUnfinished, task.localRepeat?.skipped != true,
                  let goal = byGoal[c.goalID], goal.status.acceptsNewRecommendations,
                  goal.materialKeys.allSatisfy({ mounted.contains($0.library) }),
                  let remaining = try? PlanRemainder(item: task, now: now, catalog: catalog, settings: settings),
                  shown.insert(c.reviewIdentity).inserted else { return nil }
            return Self(cycle: cycle, week: week, commitment: c, goal: goal, item: task,
                        remaining: remaining, decision: DayClosingDecision(item: task, now: now,
                                                                           settings: settings, catalog: catalog))
        }
    }
}

@MainActor
enum GoalDayLink {
    /// Resolve the whole list once. This avoids re-scanning the archive for each row in Today.
    static func index(model: Workspace, store: PlanStore, cycle: GoalCycle)
        -> [UUID: [(link: GoalTaskLink, goal: GoalItem)]] {
        let goals = model.goals
        guard goals.hasPersistedArchive, goals.issue == nil else { return [:] }
        let links = goals.links(for: cycle.id)
        guard !links.isEmpty else { return [:] }
        let visible = GoalTaskAccess.visibleItems(model: model, store: store)
        let items = Dictionary(grouping: visible, by: \.reviewIdentity)
        let mounted = Set(model.shelves.map(\.id))
        let byGoal = Dictionary(goals.goals(in: cycle.id).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = [UUID: [(link: GoalTaskLink, goal: GoalItem)]]()
        for link in links {
            guard let group = items[link.reviewIdentity], group.count == 1, let item = group.first,
                  link.origin == GoalStore.sourceOrigin(for: item.origin),
                  link.remoteID == nil || item.remoteID == link.remoteID,
                  link.sourceDocumentKey.map({ mounted.contains($0.library) }) ?? true,
                  let goal = byGoal[link.goalID],
                  goal.materialKeys.allSatisfy({ mounted.contains($0.library) }) else { continue }
            result[item.reviewIdentity, default: []].append((link, goal))
        }
        return result
    }
}

struct GoalDayCommitments: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var goals: GoalStore
    let rows: [GoalDayRow]
    var tags: [UUID: [DayRoutineModel.MorningSuggestion.Tag]] = [:]
    var picked = Set<UUID>()
    var onPick: ((PlanItem) -> Void)? = nil
    @UIState private var request: GoalDayRequest?

    private enum Copy {
        static let risk = "仍需核对的承诺"
        static let note = "取消补排会保留原来的进展与用时。"
        static let add = "加入今日排期"
        static let undo = "取消加入"
        static let arrange = "查找空档…"
        static let interruption = "插单预览…"
    }

    var body: some View {
        if let first = rows.first {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                let title = onPick == nil ? Copy.risk : GoalsUI.weekCommitmentLabel
                Label("\(title) · 第 \(first.week.index) 周 · \(rows.count) 项", systemImage: GoalsUI.icon)
                    .font(.headline)
                if onPick == nil { Text(Copy.note).font(.caption).foregroundStyle(Ink.secondary) }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        Text(verbatim: row.item.title).font(.callout.weight(.medium))
                        Text(verbatim: [row.goal.title, row.commitment.condition.label, row.decision.label]
                            .joined(separator: PlanCalendarLayout.separator))
                            .font(.caption2).foregroundStyle(Ink.secondary)
                        if let tokens = tags[row.item.id], tokens.count > 1 {
                            Text(verbatim: tokens.map(\.rawValue).joined(separator: PlanCalendarLayout.separator))
                                .font(.caption2).foregroundStyle(Ink.accent)
                        }
                        actions(row)
                    }
                    .padding(MistLayout.gap)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                }
            }
            .padding(MistLayout.interval)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .sheet(item: $request) { current in
                GoalDayActionSheet(model: model, store: store, goals: goals, request: current)
                    .id(current.id)
            }
        }
    }

    @ViewBuilder private func actions(_ row: GoalDayRow) -> some View {
        HStack(spacing: MistLayout.gap) {
            if let onPick, tags[row.item.id] != nil {
                Button(picked.contains(row.item.id) ? Copy.undo : Copy.add) { onPick(row.item) }
                    .disabled(PlanDeadline.conflicts(day: PlanPolicy.calendar.startOfDay(for: goals.clock()),
                                                    due: row.item.due))
            }
            if row.decision.exclusion == nil {
                Button(Copy.arrange) { start(row, interruption: false) }
            }
            if !row.remaining.active, let work = row.remaining.remainingMinutes, work > .zero,
               row.item.scheduleParts == nil || (row.remaining.gapMinutes ?? .zero) > .zero {
                Button(Copy.interruption) { start(row, interruption: true) }
            }
        }.font(.caption)
    }

    private func start(_ row: GoalDayRow, interruption: Bool) {
        request = GoalDayRequest(commitmentID: row.id, planRevision: store.generation,
                                 goalRevision: goals.generation, mounted: Set(model.shelves.map(\.id)),
                                 omniEnabled: model.omniEnabled, interruption: interruption)
    }
}

struct GoalEveningRiskSection: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var goals: GoalStore
    let today: Date

    var body: some View {
        let rows = GoalDayRow.current(model: model, store: store, today: today, goals: goals)
        GoalDayCommitments(model: model, store: store, goals: goals, rows: rows)
    }
}

// MARK: - Task Inspector Goal Linkage & Quick Deliverable Entry (Section 05 / 09)

struct GoalTaskInspectorSection: View {
    @ObservedObject var model: Workspace
    let item: PlanItem
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var goalStore: GoalStore

    init(model: Workspace, item: PlanItem) {
        self.model = model
        self.item = item
        plans = model.plans
        goalStore = model.goals
    }

    @UIState private var recordTarget: (cycle: GoalCycle, goal: GoalItem)?
    @UIState private var linkRequest: LinkRequest?
    @UIState private var selectedCycleID: UUID?
    @UIState private var selectedGoalID: UUID?
    @UIState private var selectedWeek: Int?
    @UIState private var linkError: String?

    private enum Copy {
        static let primary = "主归属"
        static let contributor = "贡献"
        static let recordDeliverable = "记录成果…"
        static let linkAction = "关联目标…"
        static let sheetTitle = "关联周期目标"
        static let cycleLabel = "周期"
        static let goalLabel = "目标"
        static let weekLabel = "候选周"
        static let unscheduledWeek = "未定周"
        static let roleLabel = "归属身份"
        static let primaryNotice = "该任务在此周期已有主归属，本次将以贡献身份添加。"
        static let cancel = "取消"
        static let confirm = "确认关联"
        static let staleRevision = "数据已变化，请关闭弹窗后重试。"
        static let unavailable = "当前状态不可关联目标，请关闭后重试。"
        static let missingPermission = "当前任务或目标关联资料不可见，无法关联。"
        static let notEditable = "所选周期或目标已不可编辑。"
        static let invalidWeek = "所选候选周超出该周期范围。"
        static let alreadyLinked = "该任务已关联此目标。"

        static func weekProgress(_ week: Int, total: Int) -> String { "第 \(week)/\(total) 周" }
        static func candidateWeek(_ week: Int) -> String { "候选第 \(week) 周" }
        static func weekOption(_ week: Int) -> String { "第 \(week) 周" }
        static func acceptance(_ criteria: String) -> String { "验收条件：\(criteria)" }
    }

    private struct LinkedGroup {
        let cycle: GoalCycle
        let statusLabel: String
        let weekIndex: Int?
        let links: [(link: GoalTaskLink, goal: GoalItem)]
    }

    private struct LinkCycleOption {
        let cycle: GoalCycle
        let statusLabel: String
        let goals: [GoalItem]
        let hasPrimary: Bool
    }

    private struct LinkRequest: Identifiable {
        let id = UUID()
        let planRevision: UUID
        let goalRevision: UUID
        let item: PlanItem
        let options: [LinkCycleOption]
    }

    private func cycleRank(_ cycle: GoalCycle, at now: Date) -> Int? {
        switch cycle.effectiveStatus(at: now) {
        case .active: return 0
        case .scheduled: return 1
        case .draft: return 2
        default: return nil
        }
    }

    private func orderedCycles(matching cycleIDs: Set<UUID>? = nil, at now: Date) -> [GoalCycle] {
        goalStore.cycles.compactMap { cycle -> (rank: Int, cycle: GoalCycle)? in
            if let cycleIDs, !cycleIDs.contains(cycle.id) { return nil }
            guard let rank = cycleRank(cycle, at: now) else { return nil }
            return (rank, cycle)
        }
        .sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.cycle.startWeekKey != rhs.cycle.startWeekKey {
                return lhs.cycle.startWeekKey < rhs.cycle.startWeekKey
            }
            return lhs.cycle.id.uuidString < rhs.cycle.id.uuidString
        }
        .map(\.cycle)
    }

    private func linkedGroups(at now: Date) -> [LinkedGroup] {
        guard goalStore.hasPersistedArchive, goalStore.issue == nil else { return [] }
        let origin = GoalStore.sourceOrigin(for: item.origin)
        let matchedCycleIDs = Set(goalStore.links.compactMap { link -> UUID? in
            guard link.isActive,
                  link.reviewIdentity == item.reviewIdentity,
                  link.origin == origin else { return nil }
            return link.cycleID
        })
        guard !matchedCycleIDs.isEmpty else { return [] }
        return orderedCycles(matching: matchedCycleIDs, at: now).compactMap { cycle in
            guard let resolved = GoalDayLink.index(model: model, store: plans,
                                                   cycle: cycle)[item.reviewIdentity],
                  !resolved.isEmpty else { return nil }
            let wk = try? GoalCycleCalendar.weekIndex(containing: now, in: cycle)
            return LinkedGroup(
                cycle: cycle,
                statusLabel: cycle.effectiveStatus(at: now).label,
                weekIndex: wk,
                links: resolved
            )
        }
    }

    private func linkCycleOptions(at now: Date) -> [LinkCycleOption] {
        guard goalStore.hasPersistedArchive,
              plans.issue == nil,
              goalStore.issue == nil,
              goalStore.pendingReceipt == nil,
              item.status.countsAsWork else { return [] }
        let visible = GoalTaskAccess.visibleItems(model: model, store: plans)
        let matches = visible.filter { $0.reviewIdentity == item.reviewIdentity }
        guard matches.count == 1, matches.first == item else { return [] }
        let mounted = Set(model.shelves.map(\.id))
        let origin = GoalStore.sourceOrigin(for: item.origin)
        let existingByCycle = Dictionary(
            grouping: goalStore.links.filter {
                $0.isActive && $0.reviewIdentity == item.reviewIdentity && $0.origin == origin
            },
            by: \.cycleID
        )
        return orderedCycles(at: now).compactMap { cycle in
            let existing = existingByCycle[cycle.id] ?? []
            let linkedGoalIDs = Set(existing.map(\.goalID))
            let availableGoals = goalStore.goals(in: cycle.id).filter { goal in
                goal.status == .active
                    && goal.materialKeys.allSatisfy { mounted.contains($0.library) }
                    && !linkedGoalIDs.contains(goal.id)
            }
            guard !availableGoals.isEmpty else { return nil }
            return LinkCycleOption(
                cycle: cycle,
                statusLabel: cycle.effectiveStatus(at: now).label,
                goals: availableGoals,
                hasPrimary: existing.contains(where: \.isPrimaryGoal)
            )
        }
    }

    private func weekChoices(for cycle: GoalCycle) -> [Int] {
        guard cycle.executionWeeks > 0 else { return [] }
        return Array(1...cycle.executionWeeks)
    }

    private func openLinkSheet(options: [LinkCycleOption]) {
        guard let firstCycle = options.first, let firstGoal = firstCycle.goals.first else { return }
        selectedCycleID = firstCycle.cycle.id
        selectedGoalID = firstGoal.id
        selectedWeek = nil
        linkError = nil
        linkRequest = LinkRequest(
            planRevision: plans.generation,
            goalRevision: goalStore.generation,
            item: item,
            options: options
        )
    }

    private func submitLink(request: LinkRequest, cycleID: UUID, goalID: UUID, candidateWeekIndex: Int?) {
        guard plans.generation == request.planRevision,
              goalStore.generation == request.goalRevision else {
            linkError = Copy.staleRevision
            return
        }
        guard goalStore.hasPersistedArchive,
              plans.issue == nil,
              goalStore.issue == nil,
              goalStore.pendingReceipt == nil else {
            linkError = Copy.unavailable
            return
        }
        let visible = GoalTaskAccess.visibleItems(model: model, store: plans)
        let matches = visible.filter { $0.reviewIdentity == request.item.reviewIdentity }
        guard matches.count == 1, let liveItem = matches.first else {
            linkError = Copy.missingPermission
            return
        }
        guard liveItem == request.item, liveItem == item else {
            linkError = Copy.staleRevision
            return
        }
        guard liveItem.status.countsAsWork else {
            linkError = Copy.unavailable
            return
        }
        let now = goalStore.clock()
        guard let cycle = goalStore.cycles.first(where: { $0.id == cycleID }),
              cycleRank(cycle, at: now) != nil,
              let goal = goalStore.goals(in: cycle.id).first(where: { $0.id == goalID }),
              goal.status == .active else {
            linkError = Copy.notEditable
            return
        }
        let mounted = Set(model.shelves.map(\.id))
        guard goal.materialKeys.allSatisfy({ mounted.contains($0.library) }) else {
            linkError = Copy.missingPermission
            return
        }
        if let week = candidateWeekIndex, !(week >= 1 && week <= cycle.executionWeeks) {
            linkError = Copy.invalidWeek
            return
        }
        let origin = GoalStore.sourceOrigin(for: liveItem.origin)
        let existingLinks = goalStore.links(for: cycle.id).filter {
            $0.reviewIdentity == liveItem.reviewIdentity && $0.origin == origin
        }
        guard !existingLinks.contains(where: { $0.goalID == goal.id }) else {
            linkError = Copy.alreadyLinked
            return
        }
        let isPrimary = !existingLinks.contains(where: \.isPrimaryGoal)
        do {
            try goalStore.linkTask(
                liveItem,
                toGoal: goal.id,
                isPrimary: isPrimary,
                candidateWeekIndex: candidateWeekIndex,
                expectedRevision: request.goalRevision
            )
            linkRequest = nil
        } catch {
            linkError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func linkSheet(request: LinkRequest, isAvailable: Bool) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(Copy.sheetTitle).font(.headline)
            if isAvailable,
               let activeOption = request.options.first(where: { $0.cycle.id == selectedCycleID }) ?? request.options.first,
               let activeGoal = activeOption.goals.first(where: { $0.id == selectedGoalID }) ?? activeOption.goals.first {
                let cycleBinding = Binding<UUID>(
                    get: { activeOption.cycle.id },
                    set: { newID in
                        selectedCycleID = newID
                        if let next = request.options.first(where: { $0.cycle.id == newID }) {
                            if !next.goals.contains(where: { $0.id == selectedGoalID }) {
                                selectedGoalID = next.goals.first?.id
                            }
                            if let week = selectedWeek, !(week >= 1 && week <= next.cycle.executionWeeks) {
                                selectedWeek = nil
                            }
                        }
                        linkError = nil
                    }
                )
                let goalBinding = Binding<UUID>(
                    get: { activeGoal.id },
                    set: { newID in
                        selectedGoalID = newID
                        linkError = nil
                    }
                )
                let weekBinding = Binding<Int?>(
                    get: { selectedWeek },
                    set: { newWeek in
                        selectedWeek = newWeek
                        linkError = nil
                    }
                )
                Picker(Copy.cycleLabel, selection: cycleBinding) {
                    ForEach(request.options, id: \.cycle.id) { option in
                        Text(verbatim: [option.cycle.title, option.statusLabel]
                            .joined(separator: PlanCalendarLayout.separator))
                            .tag(option.cycle.id)
                    }
                }
                Picker(Copy.goalLabel, selection: goalBinding) {
                    ForEach(activeOption.goals, id: \.id) { goal in
                        Text(verbatim: goal.title).tag(goal.id)
                    }
                }
                Picker(Copy.weekLabel, selection: weekBinding) {
                    Text(Copy.unscheduledWeek).tag(Int?.none)
                    ForEach(weekChoices(for: activeOption.cycle), id: \.self) { week in
                        Text(verbatim: Copy.weekOption(week)).tag(Int?.some(week))
                    }
                }
                HStack {
                    Text(Copy.roleLabel).font(.caption).foregroundStyle(Ink.secondary)
                    Spacer()
                    Text(activeOption.hasPrimary ? Copy.contributor : Copy.primary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(activeOption.hasPrimary ? Ink.secondary : Ink.accent)
                }
                if activeOption.hasPrimary {
                    Text(Copy.primaryNotice)
                        .font(.caption)
                        .foregroundStyle(Ink.secondary)
                }
                if let linkError {
                    Text(verbatim: linkError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button(Copy.cancel) { linkRequest = nil }
                    Button(Copy.confirm) {
                        submitLink(
                            request: request,
                            cycleID: activeOption.cycle.id,
                            goalID: activeGoal.id,
                            candidateWeekIndex: selectedWeek
                        )
                    }
                }
            } else {
                Text(Copy.unavailable).font(.caption).foregroundStyle(Ink.secondary)
                HStack {
                    Spacer()
                    Button(Copy.cancel) { linkRequest = nil }
                }
            }
        }
        .padding(MistLayout.interval)
        .frame(minWidth: 360)
    }

    var body: some View {
        let now = goalStore.clock()
        let groups = linkedGroups(at: now)
        let options = linkCycleOptions(at: now)
        if !groups.isEmpty || !options.isEmpty {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Label(GoalsUI.cycleGoalLabel, systemImage: GoalsUI.icon).font(.headline)
                    Spacer()
                    if !options.isEmpty {
                        Button(Copy.linkAction) {
                            openLinkSheet(options: options)
                        }
                        .font(.caption)
                    }
                }
                ForEach(groups, id: \.cycle.id) { group in
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        HStack {
                            Text(verbatim: [group.cycle.title, group.statusLabel]
                                .joined(separator: PlanCalendarLayout.separator))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Ink.secondary)
                            Spacer()
                            if let wk = group.weekIndex {
                                Text(verbatim: Copy.weekProgress(wk, total: group.cycle.executionWeeks))
                                    .font(.caption).foregroundStyle(Ink.secondary)
                            }
                        }
                        ForEach(group.links, id: \.link.id) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(verbatim: entry.goal.title).font(.callout.weight(.medium)).lineLimit(2)
                                    Spacer()
                                    Text(entry.link.isPrimaryGoal ? Copy.primary : Copy.contributor)
                                        .font(.caption2)
                                        .foregroundStyle(entry.link.isPrimaryGoal ? Ink.accent : Ink.secondary)
                                }
                                Text(verbatim: Copy.acceptance(entry.goal.acceptanceCriteria))
                                    .font(.caption2).foregroundStyle(Ink.secondary).lineLimit(2)
                                HStack {
                                    if let cw = entry.link.candidateWeekIndex {
                                        Text(verbatim: Copy.candidateWeek(cw))
                                            .font(.caption2).foregroundStyle(Ink.secondary)
                                    }
                                    Spacer()
                                    Button(Copy.recordDeliverable) {
                                        recordTarget = (group.cycle, entry.goal)
                                    }
                                    .font(.caption)
                                }
                            }
                            .padding(MistLayout.gap)
                            .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                        }
                    }
                }
            }
            .sheet(isPresented: Binding(get: { recordTarget != nil }, set: { if !$0 { recordTarget = nil } })) {
                if let target = recordTarget,
                   let group = groups.first(where: { $0.cycle.id == target.cycle.id }),
                   let entry = group.links.first(where: { $0.goal.id == target.goal.id }) {
                    GoalObservationSheet(
                        goalStore: goalStore, cycle: group.cycle,
                        goal: entry.goal, metric: entry.goal.primaryMetric
                    )
                }
            }
            .sheet(item: $linkRequest) { request in
                let visible = GoalTaskAccess.visibleItems(model: model, store: plans)
                let matches = visible.filter { $0.reviewIdentity == request.item.reviewIdentity }
                let liveItem = matches.count == 1 ? matches.first : nil
                let mounted = Set(model.shelves.map(\.id))
                let isAvailable = plans.generation == request.planRevision
                    && goalStore.generation == request.goalRevision
                    && goalStore.hasPersistedArchive
                    && plans.issue == nil
                    && goalStore.issue == nil
                    && goalStore.pendingReceipt == nil
                    && liveItem == request.item
                    && liveItem == item
                    && (liveItem?.status.countsAsWork ?? false)
                    && !options.isEmpty
                    && options.count == request.options.count
                    && zip(options, request.options).allSatisfy { current, captured in
                        let cycleGoals = goalStore.goals(in: current.cycle.id)
                        return current.cycle.id == captured.cycle.id
                            && current.goals.map(\.id) == captured.goals.map(\.id)
                            && captured.goals.allSatisfy { candidate in
                                guard let liveGoal = cycleGoals.first(where: { $0.id == candidate.id }) else {
                                    return false
                                }
                                return liveGoal.status == .active
                                    && liveGoal.materialKeys.allSatisfy { mounted.contains($0.library) }
                            }
                    }
                linkSheet(request: request, isAvailable: isAvailable)
                    .id(request.id)
            }
        }
    }
}

// MARK: - Focus Rail Goal Badge (Section 09)

struct GoalFocusHeaderBadge: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goals: GoalStore
    let item: PlanItem

    var body: some View {
        if let cycle = goals.activeCycle,
           let goal = GoalDayLink.index(model: model, store: model.plans, cycle: cycle)[item.reviewIdentity]?
               .first(where: { $0.link.isPrimaryGoal })?.goal,
           let weekIndex = try? GoalCycleCalendar.weekIndex(containing: goals.clock(), in: cycle) {
            VStack(alignment: .leading, spacing: 2) {
                Label("\(goal.title) · 第 \(weekIndex)/\(cycle.executionWeeks) 周", systemImage: GoalsUI.icon)
                    .font(.caption.weight(.medium)).foregroundStyle(Ink.accent).lineLimit(2)
                Text("验收：\(goal.acceptanceCriteria)")
                    .font(.caption2).foregroundStyle(Ink.secondary).lineLimit(2)
                if let log = item.workLog, let weeks = try? GoalCycleCalendar.windows(for: cycle),
                   let week = weeks.first(where: { $0.index == weekIndex }),
                   let prior = weeks.first(where: { $0.index == weekIndex - 1 }) {
                    let effort = GoalExecutionHelper.splitEffortAcrossWeeks(
                        workLog: log, priorWeek: prior, nextWeek: week)
                    if effort.priorWeekMinutes > .zero || effort.nextWeekMinutes > .zero {
                        Text("本任务投入 · 上周 \(PlanTimeModel.formatMinutes(effort.priorWeekMinutes)) · 本周 \(PlanTimeModel.formatMinutes(effort.nextWeekMinutes))")
                            .font(.caption2).foregroundStyle(Ink.secondary)
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        }
    }
}

// MARK: - Gantt Goal Milestone Strip (Section 16)

struct GoalGanttMilestoneStrip: View {
    @ObservedObject var model: Workspace
    let onLocateWeek: (Date) -> Void
    @ObservedObject private var goalStore: GoalStore

    init(model: Workspace, onLocateWeek: @escaping (Date) -> Void) {
        self.model = model
        self.onLocateWeek = onLocateWeek
        goalStore = model.goals
    }

    private var milestones: [(goal: GoalItem, milestone: GoalMilestone, weekStart: Date?)] {
        guard goalStore.issue == nil, goalStore.hasPersistedArchive,
              let cycle = goalStore.activeCycle else { return [] }
        let mounted = Set(model.shelves.map(\.id))
        let windows = (try? GoalCycleCalendar.windows(for: cycle)) ?? []
        let byWeek = Dictionary(uniqueKeysWithValues: windows.map { ($0.index, $0.start) })
        return goalStore.goals(in: cycle.id).filter { goal in
            goal.materialKeys.allSatisfy { mounted.contains($0.library) }
        }.flatMap { g in
            g.milestones.filter { node in
                node.evidenceDocumentKey.map { mounted.contains($0.library) } ?? true
            }.sorted { $0.weekIndex < $1.weekIndex }.map { (g, $0, byWeek[$0.weekIndex]) }
        }
    }

    var body: some View {
        let rows = milestones
        if !rows.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: MistLayout.gap) {
                    Label("目标里程碑", systemImage: GoalsUI.icon)
                        .font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
                    ForEach(rows, id: \.milestone.id) { entry in
                        Button {
                            if let start = entry.weekStart { onLocateWeek(start) }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: entry.milestone.verdict == .passed ? "checkmark.circle.fill" : "flag.fill")
                                    .font(.caption2)
                                    .foregroundStyle(entry.milestone.verdict == .passed ? Ink.completion : PlanCalendarLayout.amber)
                                Text("W\(entry.milestone.weekIndex) \(entry.milestone.title)")
                                    .font(.caption).lineLimit(1)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Ink.sheet, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("\(entry.goal.title) · 未排日期的目标节点不伪造成日历占用")
                    }
                }
                .padding(.horizontal, MistLayout.interval).padding(.vertical, 4)
            }
            .background(Ink.paper)
        }
    }
}
