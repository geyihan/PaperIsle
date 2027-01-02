import SwiftUI
import IsleCore
import IslePlanning

private struct BoardGoalBadgesKey: EnvironmentKey {
    static let defaultValue: [UUID: String] = [:]
}

extension EnvironmentValues {
    var boardGoalBadges: [UUID: String] {
        get { self[BoardGoalBadgesKey.self] }
        set { self[BoardGoalBadgesKey.self] = newValue }
    }
}

@MainActor
enum TaskBoardGoalBadges {
    static let undecidedWeek = "未定周"
    static func badgeText(goalTitle: String, candidateWeekIndex: Int?) -> String {
        let week = candidateWeekIndex.flatMap { $0 > 0 ? "第 \($0) 周" : nil } ?? undecidedWeek
        let title = goalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? week : "\(title) · \(week)"
    }

    static func make(model: Workspace, store: PlanStore, selectedGoalID: UUID?) -> [UUID: String] {
        let goals = model.goals
        guard goals.hasPersistedArchive, goals.issue == nil else { return [:] }
        let ordered = (goals.activeCycle.map { [$0] } ?? []) + goals.scheduledCycles + goals.draftCycles
        return make(
            cycleIDs: ordered.map(\.id), goals: goals.goals, links: goals.links,
            items: GoalTaskAccess.visibleItems(model: model, store: store),
            mounted: Set(model.shelves.map(\.id)), selectedGoalID: selectedGoalID
        )
    }

    static func make(
        cycleIDs: [UUID], goals: [GoalItem], links: [GoalTaskLink],
        items: [PlanItem], mounted: Set<UUID>, selectedGoalID: UUID?
    ) -> [UUID: String] {
        guard !cycleIDs.isEmpty, !goals.isEmpty, !links.isEmpty, !items.isEmpty else { return [:] }
        var cycleRank = [UUID: Int]()
        for (index, id) in cycleIDs.enumerated() where cycleRank[id] == nil { cycleRank[id] = index }
        var byGoal = [UUID: GoalItem]()
        for goal in goals where cycleRank[goal.cycleID] != nil && byGoal[goal.id] == nil { byGoal[goal.id] = goal }
        let byIdentity = Dictionary(grouping: items, by: \.reviewIdentity)
        var chosen = [UUID: (rank: Int, primary: Bool, badge: String)]()
        for link in links {
            guard link.isActive, let rank = cycleRank[link.cycleID],
                  selectedGoalID == nil || link.goalID == selectedGoalID,
                  let group = byIdentity[link.reviewIdentity], group.count == 1, let item = group.first,
                  link.origin == GoalStore.sourceOrigin(for: item.origin),
                  link.remoteID == nil || item.remoteID == link.remoteID,
                  link.sourceDocumentKey.map({ mounted.contains($0.library) }) ?? true,
                  let goal = byGoal[link.goalID], goal.cycleID == link.cycleID,
                  goal.materialKeys.allSatisfy({ mounted.contains($0.library) }) else { continue }
            if let existing = chosen[item.reviewIdentity],
               rank > existing.rank || (rank == existing.rank && (!link.isPrimaryGoal || existing.primary)) {
                continue
            }
            chosen[item.reviewIdentity] = (rank, link.isPrimaryGoal, badgeText(goalTitle: goal.title, candidateWeekIndex: link.candidateWeekIndex))
        }
        return chosen.mapValues(\.badge)
    }
}
