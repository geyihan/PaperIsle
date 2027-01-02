import Foundation
import IslePlanning

enum GoalTaskOutcomePolicy {
    private static let keyPrefix = "goal-task-outcome:"

    static func append(
        link: GoalTaskLink,
        item: PlanItem,
        goal: GoalItem,
        cycle: GoalCycle,
        now: Date,
        observations: inout [GoalObservation]
    ) throws {
        let cycleStatus = cycle.effectiveStatus(at: now)
        guard link.isActive,
              link.countsAsOutcome == true,
              link.cycleID == cycle.id,
              link.goalID == goal.id,
              goal.cycleID == cycle.id,
              goal.status == .active,
              goal.primaryMetric.kind == .count,
              cycleStatus == .active || cycleStatus == .pendingReview,
              link.reviewIdentity == item.reviewIdentity,
              link.origin == GoalStore.sourceOrigin(for: item.origin),
              !item.missing,
              item.status == .done,
              item.localRepeat?.skipped != true,
              let done = item.completed,
              done <= now
        else { return }

        if link.origin == .omniFocus {
            guard let remoteID = item.remoteID, !remoteID.isEmpty,
                  let linkRemoteID = link.remoteID, !linkRemoteID.isEmpty,
                  remoteID == linkRemoteID || TaskLinkPolicy.isOccurrence(remoteID, of: linkRemoteID)
            else { return }
        }

        let bounds = try GoalCycleCalendar.executionBounds(for: cycle)
        guard done >= bounds.start, done < bounds.endExclusive else { return }
        if let endedEarlyAt = cycle.endedEarlyAt, done >= endedEarlyAt { return }

        let key = "\(keyPrefix)\(link.origin.rawValue):\(link.reviewIdentity.uuidString)"
        guard !observations.contains(where: {
            $0.goalID == goal.id && ($0.deliverableKey == key || $0.linkedTaskID == item.id)
        }) else { return }

        let metric = goal.primaryMetric
        let observation = GoalObservation(
            cycleID: cycle.id,
            goalID: goal.id,
            metricID: metric.id,
            kind: .deliverable,
            deliverableKey: key,
            effectiveAt: done,
            recordedAt: now,
            unit: metric.unit,
            verdict: .passed,
            linkedTaskID: item.id,
            sourceOrigin: link.origin,
            remoteSourceID: item.remoteID
        )
        observations = try GoalMetricEngine.prepareObservation(
            observation,
            for: goal,
            metric: metric,
            cycle: cycle,
            existing: observations,
            now: now
        ).updatedList
    }
}
