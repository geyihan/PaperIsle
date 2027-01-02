import Foundation
import Testing
import IsleCore
import IslePlanning
@testable import PaperIsle

@MainActor
struct TaskBoardGoalBadgeTests {
    private static let metric = GoalMetric(name: "总数", kind: .count, unit: "篇", targetCount: 3)

    private func goal(_ cycleID: UUID, _ title: String) -> GoalItem {
        GoalItem(cycleID: cycleID, title: title, expectedOutcome: "成果", acceptanceCriteria: "通过", targetWeek: 3, primaryMetric: Self.metric)
    }

    @Test func candidateWeekAndFiltering() {
        let active = UUID(), scheduled = UUID(), other = UUID(), lib = UUID(), unmounted = UUID()
        let item = PlanItem(title: "示例"), undecided = PlanItem(title: "待定"), dup = PlanItem(title: "重复")
        let gActive = goal(active, "目标"), gSched = goal(scheduled, "排期"), gOther = goal(other, "过期")
        let doc = GoalDocumentRef(library: lib, document: UUID())
        let badDoc = GoalDocumentRef(library: unmounted, document: UUID())
        let links = [
            GoalTaskLink(cycleID: scheduled, goalID: gSched.id, taskID: item.id, reviewIdentity: item.reviewIdentity, origin: .local, candidateWeekIndex: 5, sourceDocumentKey: doc),
            GoalTaskLink(cycleID: active, goalID: gActive.id, taskID: item.id, reviewIdentity: item.reviewIdentity, origin: .local, candidateWeekIndex: 2, sourceDocumentKey: doc),
            GoalTaskLink(cycleID: active, goalID: gActive.id, taskID: undecided.id, reviewIdentity: undecided.reviewIdentity, origin: .local, candidateWeekIndex: nil, sourceDocumentKey: doc),
            GoalTaskLink(cycleID: active, goalID: gSched.id, taskID: undecided.id, reviewIdentity: undecided.reviewIdentity, origin: .local, candidateWeekIndex: 1, sourceDocumentKey: doc),
            GoalTaskLink(cycleID: active, goalID: gActive.id, taskID: undecided.id, reviewIdentity: undecided.reviewIdentity, origin: .local, candidateWeekIndex: 1, sourceDocumentKey: badDoc),
            GoalTaskLink(cycleID: other, goalID: gOther.id, taskID: undecided.id, reviewIdentity: undecided.reviewIdentity, origin: .local, candidateWeekIndex: 1, sourceDocumentKey: doc),
            GoalTaskLink(cycleID: active, goalID: gActive.id, taskID: dup.id, reviewIdentity: dup.reviewIdentity, origin: .local, candidateWeekIndex: 1, sourceDocumentKey: doc),
        ]
        let items = [item, undecided, dup, dup]
        let all = TaskBoardGoalBadges.make(cycleIDs: [active, scheduled], goals: [gActive, gSched, gOther], links: links, items: items, mounted: [lib], selectedGoalID: nil)
        #expect(all == [item.reviewIdentity: "目标 · 第 2 周", undecided.reviewIdentity: "目标 · 未定周"])
        let filtered = TaskBoardGoalBadges.make(cycleIDs: [active, scheduled], goals: [gActive, gSched, gOther], links: links, items: items, mounted: [lib], selectedGoalID: gSched.id)
        #expect(filtered == [item.reviewIdentity: "排期 · 第 5 周"])
        #expect(TaskBoardGoalBadges.badgeText(goalTitle: "目标", candidateWeekIndex: 0) == "目标 · 未定周")
    }
}
