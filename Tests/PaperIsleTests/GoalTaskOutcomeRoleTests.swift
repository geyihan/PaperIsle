import Foundation
import IslePlanning
import Testing
@testable import PaperIsle

struct GoalTaskOutcomeRoleTests {
    private static func makeGoal(cycleID: UUID, title: String) -> GoalItem {
        GoalItem(
            cycleID: cycleID,
            title: title,
            expectedOutcome: "交付",
            acceptanceCriteria: "完成",
            targetWeek: 1,
            primaryMetric: GoalMetric(name: "验收", kind: .count, unit: "项", targetCount: 3, requiresEvidence: true)
        )
    }

    @Test func preservesOutcomeFlagOnDemotedPrimaryWithoutTransferringToNewPrimary() throws {
        let now = Date.now
        let cycle = GoalCycle(title: "周期", startWeekKey: "2027-01-04", status: .active, checkpointWeeks: [])
        let goalA = Self.makeGoal(cycleID: cycle.id, title: "目标 A")
        let goalB = Self.makeGoal(cycleID: cycle.id, title: "目标 B")
        let item = PlanItem(title: "任务", status: .done, completed: now)
        var doc = GoalArchiveDocument(cycles: [cycle], goals: [goalA, goalB])

        let linkedA = try GoalStore.applyTaskLink(item, toGoal: goalA.id, isPrimary: true, in: &doc, at: now)
        let indexA = try #require(doc.links.firstIndex { $0.id == linkedA.id })
        doc.links[indexA].countsAsOutcome = true

        try GoalStore.applyTaskLink(item, toGoal: goalB.id, isPrimary: true, in: &doc, at: now)

        let activeLinks = doc.links.filter { $0.isActive }
        #expect(activeLinks.count == 2)
        let activeA = try #require(activeLinks.first { $0.goalID == goalA.id })
        let activeB = try #require(activeLinks.first { $0.goalID == goalB.id })
        #expect(!activeA.isPrimaryGoal)
        #expect(activeA.countsAsOutcome == true)
        #expect(activeB.isPrimaryGoal)
        #expect(activeB.countsAsOutcome == nil)
    }
}
