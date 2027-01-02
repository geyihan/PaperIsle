import Foundation
import IslePlanning
import Testing
@testable import PaperIsle

struct GoalTaskOutcomePolicyTests {
    private enum Fixture {
        static let cycleTitle = "周期"
        static let startWeekKey = "2027-01-04"
        static let goalTitle = "样例"
        static let expectedOutcome = "交付"
        static let acceptanceCriteria = "完成"
        static let metricName = "验收"
        static let metricUnit = "项"
        static let targetCount = 3
        static let itemTitle = "示例"

        static func make(requiresEvidence: Bool = true) throws -> (GoalCycle, GoalItem, PlanItem, Date) {
            let cycle = GoalCycle(title: cycleTitle, startWeekKey: startWeekKey, status: .active, checkpointWeeks: [])
            let now = try GoalCycleCalendar.executionBounds(for: cycle).start
            let goal = GoalItem(
                cycleID: cycle.id,
                title: goalTitle,
                expectedOutcome: expectedOutcome,
                acceptanceCriteria: acceptanceCriteria,
                targetWeek: 1,
                primaryMetric: GoalMetric(name: metricName, kind: .count, unit: metricUnit, targetCount: targetCount, requiresEvidence: requiresEvidence)
            )
            let item = PlanItem(title: itemTitle, status: .done, completed: now)
            return (cycle, goal, item, now)
        }
    }

    @Test func skipsByDefaultAndDeduplicatesExplicitOutcome() throws {
        let (cycle, goal, item, now) = try Fixture.make()
        var link = GoalTaskLink(cycleID: cycle.id, goalID: goal.id, taskID: item.id, reviewIdentity: item.reviewIdentity, origin: GoalStore.sourceOrigin(for: item.origin))
        var observations: [GoalObservation] = []

        let encoded = try JSONEncoder().encode(link)
        let jsonObject = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        #expect(jsonObject?["countsAsOutcome"] == nil)
        let decoded = try JSONDecoder().decode(GoalTaskLink.self, from: encoded)
        #expect(decoded.countsAsOutcome == nil)

        try GoalTaskOutcomePolicy.append(link: decoded, item: item, goal: goal, cycle: cycle, now: now, observations: &observations)
        #expect(observations.isEmpty)

        link.countsAsOutcome = true
        try GoalTaskOutcomePolicy.append(link: link, item: item, goal: goal, cycle: cycle, now: now, observations: &observations)
        try GoalTaskOutcomePolicy.append(link: link, item: item, goal: goal, cycle: cycle, now: now, observations: &observations)
        #expect(observations.count == 1)
        #expect(observations.first?.verdict == .pendingVerification)
        #expect(observations.first?.linkedTaskID == item.id)
    }

    @Test func preservesExistingObservationWithoutOverwriting() throws {
        let (cycle, goal, item, now) = try Fixture.make()
        let link = GoalTaskLink(cycleID: cycle.id, goalID: goal.id, taskID: item.id, reviewIdentity: item.reviewIdentity, origin: GoalStore.sourceOrigin(for: item.origin), countsAsOutcome: true)
        var observations: [GoalObservation] = []

        try GoalTaskOutcomePolicy.append(link: link, item: item, goal: goal, cycle: cycle, now: now, observations: &observations)
        try #require(observations.count == 1)
        observations[0].verdict = .revoked
        try GoalTaskOutcomePolicy.append(link: link, item: item, goal: goal, cycle: cycle, now: now, observations: &observations)
        try #require(observations.count == 1)
        #expect(observations[0].verdict == .revoked)
    }

    @Test func passesImmediatelyAndDeduplicatesWhenEvidenceNotRequired() throws {
        let (cycle, goal, item, now) = try Fixture.make(requiresEvidence: false)
        let link = GoalTaskLink(cycleID: cycle.id, goalID: goal.id, taskID: item.id, reviewIdentity: item.reviewIdentity, origin: GoalStore.sourceOrigin(for: item.origin), countsAsOutcome: true)
        var observations: [GoalObservation] = []

        try GoalTaskOutcomePolicy.append(link: link, item: item, goal: goal, cycle: cycle, now: now, observations: &observations)
        try GoalTaskOutcomePolicy.append(link: link, item: item, goal: goal, cycle: cycle, now: now, observations: &observations)
        #expect(observations.count == 1)
        #expect(observations.first?.verdict == .passed)
        #expect(observations.first?.linkedTaskID == item.id)

        let eval = try GoalMetricEngine.evaluate(goal: goal, observations: observations, cycle: cycle, currentWeekIndex: nil, now: now)
        #expect(eval.primary.passedCount == 1)
    }

    @Test func skipsMissingTaskMismatchedReviewIdentityAndArchivedCycle() throws {
        let (cycle, goal, item, now) = try Fixture.make()
        let link = GoalTaskLink(cycleID: cycle.id, goalID: goal.id, taskID: item.id, reviewIdentity: item.reviewIdentity, origin: GoalStore.sourceOrigin(for: item.origin), countsAsOutcome: true)
        var observations: [GoalObservation] = []

        var missingItem = item
        missingItem.missing = true
        try GoalTaskOutcomePolicy.append(link: link, item: missingItem, goal: goal, cycle: cycle, now: now, observations: &observations)
        #expect(observations.isEmpty)

        var mismatchedReviewItem = item
        mismatchedReviewItem.reviewID = UUID()
        try GoalTaskOutcomePolicy.append(link: link, item: mismatchedReviewItem, goal: goal, cycle: cycle, now: now, observations: &observations)
        #expect(observations.isEmpty)

        var archivedCycle = cycle
        archivedCycle.status = .archived
        try GoalTaskOutcomePolicy.append(link: link, item: item, goal: goal, cycle: archivedCycle, now: now, observations: &observations)
        #expect(observations.isEmpty)
    }
}
