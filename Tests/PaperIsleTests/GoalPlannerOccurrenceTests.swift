import Foundation
import Testing
import IsleCore
import IslePlanning
@testable import PaperIsle

@MainActor
struct GoalPlannerOccurrenceTests {
    @Test func selectsOnlyHistoricalOccurrence() {
        let cycle = UUID(), originalID = UUID(), oldReview = UUID(), wrongReview = UUID(), unmounted = UUID()
        let metric = GoalMetric(name: "总数", kind: .count, unit: "篇", targetCount: 1)
        let goal = GoalItem(cycleID: cycle, title: "目标", expectedOutcome: "成果", acceptanceCriteria: "通过", targetWeek: 1, primaryMetric: metric)
        let successor = PlanItem(id: originalID, reviewID: UUID(), title: "新一期", origin: .omniFocus, remoteID: "sample")
        let historical = PlanItem(reviewID: oldReview, title: "旧一期", origin: .omniFocus, status: .done, completed: .now, remoteID: "sample.1")
        let wrongRemote = PlanItem(reviewID: wrongReview, title: "错远端", origin: .omniFocus, status: .done, completed: .now, remoteID: "other")
        let unmountedItem = PlanItem(title: "未挂载")
        let links = [
            GoalTaskLink(cycleID: cycle, goalID: goal.id, taskID: originalID, reviewIdentity: oldReview, origin: .omniFocus, remoteID: "sample"),
            GoalTaskLink(cycleID: cycle, goalID: goal.id, taskID: UUID(), reviewIdentity: wrongReview, origin: .omniFocus, remoteID: "sample"),
            GoalTaskLink(cycleID: cycle, goalID: goal.id, taskID: unmountedItem.id, reviewIdentity: unmountedItem.reviewIdentity, origin: .local, candidateWeekIndex: nil, sourceDocumentKey: GoalDocumentRef(library: unmounted, document: UUID()))
        ]
        let resolved = GoalPlannerFilterCache.index(links: links, goals: [goal], visible: [successor, historical, wrongRemote, unmountedItem], mounted: [])
        #expect(Set(resolved.keys) == [historical.id])
        #expect(resolved[successor.id] == nil)
        #expect(resolved[wrongRemote.id] == nil)
        #expect(resolved[unmountedItem.id] == nil)
        #expect(resolved[historical.id]?.count == 1)
    }
}
