import IsleCore
import IslePlanning
import OSLog
import SwiftUI

enum GoalPlannerFilterCopy {
    static let menuTitle = "目标筛选"
    static let allGoals = "全部目标"
    static let weekLabel = "候选周"
    static let allWeeks = "全部周"
    static let unscheduledWeek = "未定周"
    static let clear = "清除目标筛选"
    static let missingCycle = "周期已失效"
    static let missingGoal = "目标已移除"
    static let emptyCycles = "暂无可选周期"
    static let noGoals = "暂无目标"
    static let invalidWeek = "无效周"
    static let summaryNote = "摘要仍统计全部任务"
    static let separator = " · "
    static func week(_ index: Int) -> String { "第 \(index) 周" }
}

struct GoalPlannerFilter: Equatable, Hashable, Sendable {
    enum CandidateWeek: Equatable, Hashable, Sendable {
        case all
        case none
        case week(Int)

        func matches(_ index: Int?) -> Bool {
            switch self {
            case .all: true
            case .none: index == nil
            case .week(let target): index == target
            }
        }

        func title(executionWeeks: Int?) -> String {
            switch self {
            case .all: return GoalPlannerFilterCopy.allWeeks
            case .none: return GoalPlannerFilterCopy.unscheduledWeek
            case .week(let index):
                if let executionWeeks,
                   !GoalCyclePolicy.executionWeeksRange.contains(executionWeeks)
                       || !(GoalCyclePolicy.executionWeeksRange.lowerBound...executionWeeks).contains(index) {
                    return GoalPlannerFilterCopy.invalidWeek
                }
                return GoalPlannerFilterCopy.week(index)
            }
        }
    }

    static let log = GoalArchivePolicy.log

    var cycleID: UUID
    var goalID: UUID?
    var candidateWeek: CandidateWeek = .all

    @MainActor
    static func editableCycles(in goals: GoalStore) -> [GoalCycle] {
        var seen = Set<UUID>()
        let raw = goals.draftCycles + goals.scheduledCycles + [goals.activeCycle].compactMap { $0 }
        return raw.filter { seen.insert($0.id).inserted }
    }

    @MainActor
    static func selection(for cycleID: UUID?, weekStart: Date, in goals: GoalStore) -> GoalPlannerFilter? {
        guard let cycleID, let cycle = editableCycles(in: goals).first(where: { $0.id == cycleID }) else {
            log.debug("Goal week-grid filter skipped: editableCycle=false")
            return nil
        }
        let weekKey = WeekPolicy.key(weekStart)
        let week = (try? GoalCycleCalendar.windows(for: cycle))?
            .first { !$0.isReviewWeek && $0.weekKey == weekKey }?.index
        let candidateWeek: CandidateWeek = week.flatMap {
            GoalCyclePolicy.executionWeeksRange.contains(cycle.executionWeeks)
                && (GoalCyclePolicy.executionWeeksRange.lowerBound...cycle.executionWeeks).contains($0)
                ? .week($0) : nil
        } ?? .all
        log.debug("Goal week-grid filter set: matchedWeek=\(week != nil, privacy: .public)")
        return GoalPlannerFilter(cycleID: cycle.id, goalID: nil, candidateWeek: candidateWeek)
    }
}

@MainActor
final class GoalPlannerFilterCache: ObservableObject {
    private struct IndexKey: Equatable {
        let planGeneration: UUID
        let goalGeneration: UUID
        let cycleID: UUID
        let mountedLibraries: Set<UUID>
        let omniEnabled: Bool
        let hasArchive: Bool
        let hasPlanIssue: Bool
        let hasGoalIssue: Bool
    }

    private struct ResultKey: Equatable {
        let indexKey: IndexKey
        let selection: GoalPlannerFilter
    }

    private var cachedIndexKey: IndexKey?
    private var cachedIndex: [UUID: [(link: GoalTaskLink, goal: GoalItem)]] = [:]
    private var cachedResultKey: ResultKey?
    private var cachedIDs: Set<UUID> = []

    func resolve(selection: GoalPlannerFilter, model: Workspace, store: PlanStore) -> Set<UUID> {
        let goals = model.goals
        let indexKey = IndexKey(
            planGeneration: store.generation,
            goalGeneration: goals.generation,
            cycleID: selection.cycleID,
            mountedLibraries: Set(model.shelves.map(\.id)),
            omniEnabled: model.omniEnabled,
            hasArchive: goals.hasPersistedArchive,
            hasPlanIssue: store.issue != nil,
            hasGoalIssue: goals.issue != nil
        )
        let resultKey = ResultKey(indexKey: indexKey, selection: selection)
        if cachedResultKey == resultKey { return cachedIDs }

        guard goals.hasPersistedArchive, goals.issue == nil, store.issue == nil else {
            cachedIndexKey = nil
            cachedIndex = [:]
            GoalPlannerFilter.log.debug("Goal filter empty: reason=unavailable")
            return cacheResult(resultKey, ids: [])
        }
        guard let cycle = GoalPlannerFilter.editableCycles(in: goals).first(where: { $0.id == selection.cycleID }) else {
            cachedIndexKey = nil
            cachedIndex = [:]
            GoalPlannerFilter.log.debug("Goal filter empty: reason=missingCycle")
            return cacheResult(resultKey, ids: [])
        }
        if let goalID = selection.goalID, !goals.goals(in: cycle.id).contains(where: { $0.id == goalID }) {
            GoalPlannerFilter.log.debug("Goal filter empty: reason=missingGoal")
            return cacheResult(resultKey, ids: [])
        }
        if case .week(let week) = selection.candidateWeek,
           !GoalCyclePolicy.executionWeeksRange.contains(cycle.executionWeeks)
               || !(GoalCyclePolicy.executionWeeksRange.lowerBound...cycle.executionWeeks).contains(week) {
            GoalPlannerFilter.log.debug("Goal filter empty: reason=invalidWeek")
            return cacheResult(resultKey, ids: [])
        }

        let index: [UUID: [(link: GoalTaskLink, goal: GoalItem)]]
        if cachedIndexKey == indexKey {
            index = cachedIndex
        } else {
            index = Self.index(
                links: goals.links(for: cycle.id),
                goals: goals.goals(in: cycle.id),
                visible: GoalTaskAccess.visibleItems(model: model, store: store),
                mounted: indexKey.mountedLibraries
            )
            cachedIndexKey = indexKey
            cachedIndex = index
        }

        var matched = Set<UUID>()
        for (id, entries) in index {
            for (link, goal) in entries where (selection.goalID == nil || goal.id == selection.goalID)
                && selection.candidateWeek.matches(link.candidateWeekIndex) {
                matched.insert(id)
            }
        }
        GoalPlannerFilter.log.debug("Goal filter resolved: count=\(matched.count, privacy: .public)")
        return cacheResult(resultKey, ids: matched)
    }

    static func index(
        links: [GoalTaskLink],
        goals: [GoalItem],
        visible: [PlanItem],
        mounted: Set<UUID>
    ) -> [UUID: [(link: GoalTaskLink, goal: GoalItem)]] {
        guard !links.isEmpty else { return [:] }
        let itemsByReview = Dictionary(grouping: visible, by: \.reviewIdentity)
        let goalsByID = Dictionary(goals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [UUID: [(link: GoalTaskLink, goal: GoalItem)]] = [:]
        for link in links {
            guard let group = itemsByReview[link.reviewIdentity],
                  group.count == 1,
                  let item = group.first,
                  link.origin == GoalStore.sourceOrigin(for: item.origin),
                  link.sourceDocumentKey.map({ mounted.contains($0.library) }) ?? true,
                  let goal = goalsByID[link.goalID],
                  link.cycleID == goal.cycleID,
                  goal.materialKeys.allSatisfy({ mounted.contains($0.library) }) else { continue }
            if let source = link.remoteID {
                guard let remote = item.remoteID,
                      remote == source || (item.origin == .omniFocus
                          && item.status == .done
                          && TaskLinkPolicy.isOccurrence(remote, of: source)) else { continue }
            }
            result[item.id, default: []].append((link, goal))
        }
        return result
    }

    private func cacheResult(_ key: ResultKey, ids: Set<UUID>) -> Set<UUID> {
        cachedResultKey = key
        cachedIDs = ids
        return ids
    }
}

struct GoalPlannerFilterRow: View {
    @ObservedObject var goals: GoalStore
    @Binding var selection: GoalPlannerFilter?

    var body: some View {
        let cycles = goals.hasPersistedArchive && goals.issue == nil ? GoalPlannerFilter.editableCycles(in: goals) : []
        let selectedCycle = selection.flatMap { sel in cycles.first { $0.id == sel.cycleID } }
        let selectedGoal = selectedCycle.flatMap { cycle in
            selection?.goalID.flatMap { id in goals.goals(in: cycle.id).first { $0.id == id } }
        }
        HStack(spacing: MistLayout.gap) {
            Menu {
                if cycles.isEmpty {
                    Text(GoalPlannerFilterCopy.emptyCycles)
                } else {
                    ForEach(cycles, id: \.id) { cycle in
                        Menu(cycle.title) {
                            Button(GoalPlannerFilterCopy.allGoals) {
                                selection = GoalPlannerFilter(cycleID: cycle.id, goalID: nil, candidateWeek: .all)
                            }
                            let items = goals.goals(in: cycle.id)
                            if items.isEmpty {
                                Text(GoalPlannerFilterCopy.noGoals)
                            } else {
                                Divider()
                                ForEach(items, id: \.id) { goal in
                                    Button(goal.title) {
                                        selection = GoalPlannerFilter(cycleID: cycle.id, goalID: goal.id, candidateWeek: .all)
                                    }
                                }
                            }
                        }
                    }
                }
                if selection != nil {
                    Divider()
                    Button(GoalPlannerFilterCopy.clear) { selection = nil }
                }
            } label: {
                Label(menuLabel(selectedCycle: selectedCycle), systemImage: GoalsUI.icon)
            }
            .controlSize(.small)

            if let current = selection, let cycle = selectedCycle {
                Menu {
                    Button(GoalPlannerFilterCopy.allWeeks) {
                        selection = GoalPlannerFilter(cycleID: current.cycleID, goalID: current.goalID, candidateWeek: .all)
                    }
                    Button(GoalPlannerFilterCopy.unscheduledWeek) {
                        selection = GoalPlannerFilter(cycleID: current.cycleID, goalID: current.goalID, candidateWeek: .none)
                    }
                    if GoalCyclePolicy.executionWeeksRange.contains(cycle.executionWeeks) {
                        Divider()
                        ForEach(GoalCyclePolicy.executionWeeksRange.lowerBound...cycle.executionWeeks, id: \.self) { week in
                            Button(GoalPlannerFilterCopy.week(week)) {
                                selection = GoalPlannerFilter(cycleID: current.cycleID, goalID: current.goalID, candidateWeek: .week(week))
                            }
                        }
                    }
                } label: {
                    Text("\(GoalPlannerFilterCopy.weekLabel)：\(current.candidateWeek.title(executionWeeks: cycle.executionWeeks))")
                }
                .controlSize(.small)
            }

            if let current = selection {
                let summaryText = summary(current, cycle: selectedCycle, goal: selectedGoal)
                Button(GoalPlannerFilterCopy.clear) { selection = nil }
                    .controlSize(.small)
                Text(summaryText)
                    .font(.caption)
                    .foregroundStyle(selectedCycle == nil || (current.goalID != nil && selectedGoal == nil) ? PlanCalendarLayout.amber : Ink.secondary)
                    .lineLimit(PlanCalendarLayout.secondaryLines)
                    .help(summaryText)
            }
            Spacer(minLength: .zero)
        }
    }

    private func menuLabel(selectedCycle: GoalCycle?) -> String {
        guard selection != nil else { return GoalPlannerFilterCopy.menuTitle }
        return selectedCycle?.title ?? GoalPlannerFilterCopy.missingCycle
    }

    private func summary(_ current: GoalPlannerFilter, cycle: GoalCycle?, goal: GoalItem?) -> String {
        var parts = [cycle?.title ?? GoalPlannerFilterCopy.missingCycle]
        if current.goalID != nil {
            parts.append(goal?.title ?? GoalPlannerFilterCopy.missingGoal)
        }
        parts.append(current.candidateWeek.title(executionWeeks: cycle?.executionWeeks))
        parts.append(GoalPlannerFilterCopy.summaryNote)
        return parts.joined(separator: GoalPlannerFilterCopy.separator)
    }
}
