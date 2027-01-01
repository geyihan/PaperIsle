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
    @ObservedObject private var goalStore: GoalStore

    init(model: Workspace, item: PlanItem) {
        self.model = model
        self.item = item
        goalStore = model.goals
    }

    @UIState private var recordTarget: (cycle: GoalCycle, goal: GoalItem)?

    private var linkedContext: (cycle: GoalCycle, weekIndex: Int?, links: [(link: GoalTaskLink, goal: GoalItem)])? {
        guard let cycle = goalStore.activeCycle ?? goalStore.draftCycles.first,
              let resolved = GoalDayLink.index(model: model, store: model.plans,
                                               cycle: cycle)[item.reviewIdentity] else { return nil }
        guard !resolved.isEmpty else { return nil }
        let wk = try? GoalCycleCalendar.weekIndex(containing: .now, in: cycle)
        return (cycle, wk, resolved)
    }

    var body: some View {
        if let ctx = linkedContext {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack {
                    Label(GoalsUI.cycleGoalLabel, systemImage: GoalsUI.icon).font(.headline)
                    Spacer()
                    if let wk = ctx.weekIndex {
                        Text("第 \(wk)/\(ctx.cycle.executionWeeks) 周")
                            .font(.caption).foregroundStyle(Ink.secondary)
                    }
                }
                ForEach(ctx.links, id: \.link.id) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(verbatim: entry.goal.title).font(.callout.weight(.medium)).lineLimit(2)
                            Spacer()
                            Text(entry.link.isPrimaryGoal ? "主归属" : "贡献")
                                .font(.caption2).foregroundStyle(entry.link.isPrimaryGoal ? Ink.accent : Ink.secondary)
                        }
                        Text("验收条件：\(entry.goal.acceptanceCriteria)")
                            .font(.caption2).foregroundStyle(Ink.secondary).lineLimit(2)
                        HStack {
                            if let cw = entry.link.candidateWeekIndex {
                                Text("候选第 \(cw) 周").font(.caption2).foregroundStyle(Ink.secondary)
                            }
                            Spacer()
                            Button("记录成果…") {
                                recordTarget = (ctx.cycle, entry.goal)
                            }
                            .font(.caption)
                        }
                    }
                    .padding(MistLayout.gap)
                    .background(Ink.paper, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                }
            }
            .sheet(isPresented: Binding(get: { recordTarget != nil }, set: { if !$0 { recordTarget = nil } })) {
                if let target = recordTarget, target.cycle.id == ctx.cycle.id,
                   ctx.links.contains(where: { $0.goal.id == target.goal.id }) {
                    GoalObservationSheet(
                        goalStore: goalStore, cycle: target.cycle,
                        goal: target.goal, metric: target.goal.primaryMetric
                    )
                }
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
