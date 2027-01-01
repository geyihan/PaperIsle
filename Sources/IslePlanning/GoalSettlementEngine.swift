import Foundation
import IsleCore

// MARK: - Task Snapshot Input for Pure Planning Calculations

/// Pure value-type projection of a task passed from `PaperIsle` into
/// `IslePlanning` so commitment conflict checks, live provisional scoring,
/// weekly settlement, and cycle aggregation stay completely pure & testable.
package struct GoalTaskSnapshot: Identifiable, Equatable, Sendable {
    package let id: UUID
    package let reviewIdentity: UUID
    package let origin: GoalSourceOrigin
    package let remoteID: String?
    package let isCompleted: Bool
    package let isCancelled: Bool
    package let isMissing: Bool
    package let isExtra: Bool
    package let completedAt: Date?
    package let plannedDay: Date?
    package let parentTaskID: UUID?
    package let repeatSeriesID: UUID?
    package let repeatSkipped: Bool
    package let isVisibleInCurrentScope: Bool
    package let isRestrictedByScope: Bool
    package let hasScheduleParts: Bool
    package let estimatedMinutes: Int?
    package let scheduledMinutesInWeek: Int
    package let actualSecondsInWeek: Int
    package let moveEventsInWeek: Int
    package let projectID: String?
    /// Optional dated spans retain the session boundaries needed to attribute
    /// work across changes of primary goal, without storing a second work log.
    package let workSessions: [[DateInterval]]
    package let mountedLibraryIDs: Set<UUID>?
    package let omniEnabled: Bool

    package init(
        id: UUID,
        reviewIdentity: UUID? = nil,
        origin: GoalSourceOrigin = .local,
        remoteID: String? = nil,
        isCompleted: Bool = false,
        isCancelled: Bool = false,
        isMissing: Bool = false,
        isExtra: Bool = false,
        completedAt: Date? = nil,
        plannedDay: Date? = nil,
        parentTaskID: UUID? = nil,
        repeatSeriesID: UUID? = nil,
        repeatSkipped: Bool = false,
        isVisibleInCurrentScope: Bool = true,
        isRestrictedByScope: Bool = false,
        hasScheduleParts: Bool = false,
        estimatedMinutes: Int? = nil,
        scheduledMinutesInWeek: Int = 0,
        actualSecondsInWeek: Int = 0,
        moveEventsInWeek: Int = 0,
        projectID: String? = nil,
        workSessions: [[DateInterval]] = [],
        mountedLibraryIDs: Set<UUID>? = nil,
        omniEnabled: Bool = false
    ) {
        self.id = id
        self.reviewIdentity = reviewIdentity ?? id
        self.origin = origin
        self.remoteID = remoteID
        self.isCompleted = isCompleted
        self.isCancelled = isCancelled
        self.isMissing = isMissing
        self.isExtra = isExtra
        self.completedAt = completedAt
        self.plannedDay = plannedDay
        self.parentTaskID = parentTaskID
        self.repeatSeriesID = repeatSeriesID
        self.repeatSkipped = repeatSkipped
        self.isVisibleInCurrentScope = isVisibleInCurrentScope
        self.isRestrictedByScope = isRestrictedByScope
        self.hasScheduleParts = hasScheduleParts
        self.estimatedMinutes = estimatedMinutes
        self.scheduledMinutesInWeek = scheduledMinutesInWeek
        self.actualSecondsInWeek = actualSecondsInWeek
        self.moveEventsInWeek = moveEventsInWeek
        self.projectID = projectID
        self.workSessions = workSessions
        self.mountedLibraryIDs = mountedLibraryIDs
        self.omniEnabled = omniEnabled
    }
}

// MARK: - Commitment Conflict Detection (Section 08 / B03 / B04)

package struct GoalCommitmentDraftItem: Identifiable, Equatable, Sendable {
    package let id: UUID
    package let goalID: UUID
    package let taskID: UUID
    package let reviewIdentity: UUID
    package let origin: GoalSourceOrigin
    package let remoteID: String?
    package let repeatSeriesID: UUID?
    package let condition: GoalCommitmentCondition
    package let candidateReasons: [String]
    package let unscheduledRiskMinutes: Int?

    package init(
        id: UUID = UUID(),
        goalID: UUID,
        taskID: UUID,
        reviewIdentity: UUID,
        origin: GoalSourceOrigin = .local,
        remoteID: String? = nil,
        repeatSeriesID: UUID? = nil,
        condition: GoalCommitmentCondition = .taskCompletion,
        candidateReasons: [String] = [],
        unscheduledRiskMinutes: Int? = nil
    ) {
        self.id = id
        self.goalID = goalID
        self.taskID = taskID
        self.reviewIdentity = reviewIdentity
        self.origin = origin
        self.remoteID = remoteID
        self.repeatSeriesID = repeatSeriesID
        self.condition = condition
        self.candidateReasons = candidateReasons
        self.unscheduledRiskMinutes = unscheduledRiskMinutes
    }
}

package enum GoalCommitmentConflictKind: String, Equatable, Sendable {
    case duplicateExecutionInstance
    case parentChildOverlap
    case alreadyCompletedBeforeConfirmation
    case missingOrCancelledTask
    case invalidSeries
    case restrictedByWorkScope
}

package struct GoalCommitmentConflict: Identifiable, Equatable, Sendable {
    package let id: UUID
    package let kind: GoalCommitmentConflictKind
    package let involvedDraftIDs: [UUID]
    package let message: String

    package init(id: UUID = UUID(), kind: GoalCommitmentConflictKind, involvedDraftIDs: [UUID], message: String) {
        self.id = id
        self.kind = kind
        self.involvedDraftIDs = involvedDraftIDs
        self.message = message
    }
}

package enum GoalParentChildResolution: Sendable {
    case keepParentOnly
    case keepChildrenOnly
}

// MARK: - Weekly Provisional / Settled Evaluation (Section 10 / B05-B10)

package struct GoalCommitmentEvaluation: Identifiable, Equatable, Sendable {
    package var id: UUID { commitment.id }
    package let commitment: GoalWeekCommitment
    package let verdict: GoalSettlementVerdict
    package let isProvisional: Bool
    package let occurredAt: Date?
    package let actualCount: Int?
    package let targetCount: Int?
    package let subsequentStatusNote: String?
    package let evidenceNote: String
}

package enum GoalWeekReadoutState: Equatable, Sendable {
    case uncommitted
    case provisional(fulfilled: Int, total: Int)
    case settled(fulfilled: Int, total: Int)
    case pendingVerification(fulfilled: Int, total: Int, unknownCount: Int)
    case restricted(notice: String)

    package var fractionText: String {
        switch self {
        case .uncommitted: GoalCyclePolicy.uncommittedMark
        case .provisional(let f, let t), .settled(let f, let t), .pendingVerification(let f, let t, _):
            "\(f)/\(t)"
        case .restricted: "无法完整核对"
        }
    }

    package var rateText: String {
        switch self {
        case .uncommitted, .restricted: GoalCyclePolicy.uncommittedMark
        case .provisional(let f, let t), .settled(let f, let t), .pendingVerification(let f, let t, _):
            t > 0 ? GoalMetricFormat.percent(ratio: Double(f) / Double(t)) : GoalCyclePolicy.uncommittedMark
        }
    }
}

package struct GoalWeekExecutionSummary: Equatable, Sendable {
    package let cycleID: UUID
    package let weekIndex: Int
    package let weekKey: String
    package let effectiveStart: Date?
    package let effectiveEnd: Date?
    package let state: GoalWeekReadoutState
    package let items: [GoalCommitmentEvaluation]
    package let extraCompletedTaskIDs: [UUID]
    package let extraAdditionCommitments: [GoalCommitmentEvaluation]
    package let isSettled: Bool
    package let hasRestrictedItems: Bool
    package let clearedRemoteEvidence: Bool
}

// MARK: - Cycle Aggregate Summary (Section 12 / C07 / C08 / D05)

package struct GoalCycleWeekPoint: Identifiable, Equatable, Sendable {
    package enum CoverageState: String, Equatable, Sendable {
        case settled
        case provisional
        case unconfirmed
        case pendingVerification
        case restricted
    }

    package var id: Int { weekIndex }
    package let weekIndex: Int
    package let weekKey: String
    package let coverage: CoverageState
    package let fulfilled: Int?
    package let total: Int?
    package let ratePercent: Double?
    package let goalActualMinutesByGoalID: [UUID: Int]
    package let totalActualMinutes: Int
    package let extraCompletedCount: Int
    package let moveEventCount: Int?
    package let moveCountExact: Bool
}

package struct GoalCycleExecutionAggregate: Equatable, Sendable {
    package let cycleID: UUID
    package let executionWeeks: Int
    package let settledWeekCount: Int
    package let unconfirmedWeekCount: Int
    package let pendingVerificationWeekCount: Int
    package let restrictedWeekCount: Int
    package let totalFulfilled: Int
    package let totalCommitted: Int
    /// Aggregate rate = sum(fulfilled) / sum(committed) across settled weeks;
    /// NEVER the average of per-week ratios! Nil when restricted or zero denominator.
    package let aggregateRatio: Double?
    package let aggregateRateText: String
    package let isCompleteCoverage: Bool
    package let hasRestrictedSuppression: Bool
    package let points: [GoalCycleWeekPoint]
}

// MARK: - Evidence-Based Weekly Review Prompts (Section 11)

package struct GoalReviewPrompt: Identifiable, Equatable, Sendable {
    package enum Kind: String, Sendable {
        case upcomingMilestoneUnscheduled
        case actionsDoneMetricFlat
        case effortSufficientCriteriaUnmet
        case insufficientEvidence
    }

    package let id: UUID
    package let kind: Kind
    package let goalID: UUID
    package let title: String
    package let detail: String
    package let suggestedAction: String

    package init(id: UUID = UUID(), kind: Kind, goalID: UUID, title: String, detail: String, suggestedAction: String) {
        self.id = id
        self.kind = kind
        self.goalID = goalID
        self.title = title
        self.detail = detail
        self.suggestedAction = suggestedAction
    }
}

// MARK: - Pure Settlement & Aggregation Engine

package enum GoalSettlementEngine {
    private typealias Invalid = GoalCyclePolicy.ValidationError
    private struct Occurrence: Hashable {
        let origin: GoalSourceOrigin
        let identity: UUID
    }

    private enum Units {
        static let millisecondsPerSecond = 1_000
        static let secondsPerMinute = 60
    }

    /// Use a visited set rather than assuming a trusted tree or a particular
    /// depth. A malformed parent chain cannot spin forever.
    private static func ancestors(of id: UUID, in tasks: [UUID: GoalTaskSnapshot]) -> Set<UUID> {
        var found = Set<UUID>()
        var cursor = tasks[id]?.parentTaskID
        while let parent = cursor, found.insert(parent).inserted {
            cursor = tasks[parent]?.parentTaskID
        }
        return found
    }

    private static func cutoff(for week: GoalWeekWindow, cycle: GoalCycle) -> Date {
        min(week.endExclusive, cycle.endedEarlyAt ?? week.endExclusive)
    }

    /// Detects duplicate execution instances, parent-child overlaps, already
    /// completed items (preventing mid-week backfilling), missing/cancelled tasks,
    /// and scope-restricted tasks before committing weekly commitments.
    package static func detectConflicts(
        drafts: [GoalCommitmentDraftItem],
        existingCommitments: [GoalWeekCommitment],
        tasksByID: [UUID: GoalTaskSnapshot]
    ) -> [GoalCommitmentConflict] {
        var conflicts = [GoalCommitmentConflict]()

        // Check the whole week, including additional contributions. A later
        // submission cannot duplicate an already accepted action in either direction.
        var seen = Set(existingCommitments.map { Occurrence(origin: $0.origin, identity: $0.reviewIdentity) })
        var countedSeries = Set<Occurrence>()
        var selectedSeries = Set<Occurrence>()
        for item in existingCommitments {
            if let id = item.repeatSeriesID {
                let key = Occurrence(origin: item.origin, identity: id)
                selectedSeries.insert(key)
                if case .repeatCount = item.condition { countedSeries.insert(key) }
            }
        }
        for draft in drafts {
            var duplicate = !seen.insert(Occurrence(origin: draft.origin, identity: draft.reviewIdentity)).inserted
            if let id = draft.repeatSeriesID {
                let key = Occurrence(origin: draft.origin, identity: id)
                if case .repeatCount = draft.condition {
                    duplicate = duplicate || selectedSeries.contains(key)
                    countedSeries.insert(key)
                } else if countedSeries.contains(key) {
                    duplicate = true
                }
                selectedSeries.insert(key)
            }
            if duplicate {
                conflicts.append(GoalCommitmentConflict(
                    kind: .duplicateExecutionInstance,
                    involvedDraftIDs: [draft.id],
                    message: "同一执行实例或已按次数确认的系列不能重复计入本周承诺。"
                ))
            }
        }

        let selected = Dictionary(drafts.map { ($0.taskID, $0.id) }, uniquingKeysWith: { first, _ in first })
        let prior = Set(existingCommitments.map(\.taskID))
        // Include a previous child when a new parent is selected, as well as
        // a previous parent when the child is selected later.
        for child in prior.union(selected.keys) {
            for parent in ancestors(of: child, in: tasksByID) where prior.contains(parent) || selected[parent] != nil {
                let ids = [selected[parent], selected[child]].compactMap { $0 }
                if !ids.isEmpty {
                    conflicts.append(GoalCommitmentConflict(
                        kind: .parentChildOverlap, involvedDraftIDs: ids,
                        message: "本周已选中父任务或子任务，请按整体或分项确认，避免双计。"
                    ))
                }
            }
        }

        // 3. Per-item eligibility checks (no backfilling completed tasks; reject missing/restricted).
        for draft in drafts {
            guard let task = tasksByID[draft.taskID],
                  task.id == draft.taskID, task.origin == draft.origin,
                  task.reviewIdentity == draft.reviewIdentity, task.remoteID == draft.remoteID,
                  task.repeatSeriesID == draft.repeatSeriesID else {
                conflicts.append(GoalCommitmentConflict(
                    kind: .missingOrCancelledTask,
                    involvedDraftIDs: [draft.id],
                    message: "找不到对应原任务，无法确认承诺。"
                ))
                continue
            }
            if task.isRestrictedByScope || !task.isVisibleInCurrentScope {
                conflicts.append(GoalCommitmentConflict(
                    kind: .restrictedByWorkScope,
                    involvedDraftIDs: [draft.id],
                    message: "任务不在当前授权工作范围内，无法确认承诺。"
                ))
            }
            if case .repeatCount = draft.condition, task.repeatSeriesID == nil {
                conflicts.append(GoalCommitmentConflict(
                    kind: .invalidSeries, involvedDraftIDs: [draft.id],
                    message: "仅具有可核对系列标识的重复任务可以按次数确认。"
                ))
            }
            if task.isMissing || task.isCancelled || task.repeatSkipped {
                conflicts.append(GoalCommitmentConflict(
                    kind: .missingOrCancelledTask,
                    involvedDraftIDs: [draft.id],
                    message: "已失联或已取消的任务不能确认为本周承诺。"
                ))
            }
            if task.isCompleted {
                conflicts.append(GoalCommitmentConflict(
                    kind: .alreadyCompletedBeforeConfirmation,
                    involvedDraftIDs: [draft.id],
                    message: "该任务在确认前已完成，不能倒填为本周承诺；可改记为额外成果。"
                ))
            }
        }

        return conflicts
    }

    /// Resolves parent-child overlaps and duplicate instances deterministically
    /// so each execution instance counts at most once (B04).
    package static func resolveConflicts(
        drafts: [GoalCommitmentDraftItem],
        tasksByID: [UUID: GoalTaskSnapshot],
        parentChildChoice: GoalParentChildResolution
    ) -> [GoalCommitmentDraftItem] {
        // First deduplicate by (origin, reviewIdentity), preserving first occurrence.
        var seenInstances = Set<Occurrence>()
        var deduped = [GoalCommitmentDraftItem]()
        for draft in drafts {
            let key = Occurrence(origin: draft.origin, identity: draft.reviewIdentity)
            if seenInstances.insert(key).inserted {
                deduped.append(draft)
            }
        }
        let selectedTaskIDs = Set(deduped.map(\.taskID))
        var childTaskIDs = Set<UUID>()
        var parentTaskIDs = Set<UUID>()
        for draft in deduped {
            let overlapping = ancestors(of: draft.taskID, in: tasksByID).intersection(selectedTaskIDs)
            if !overlapping.isEmpty {
                childTaskIDs.insert(draft.taskID)
                parentTaskIDs.formUnion(overlapping)
            }
        }
        return deduped.filter { draft in
            switch parentChildChoice {
            case .keepParentOnly:
                return !childTaskIDs.contains(draft.taskID)
            case .keepChildrenOnly:
                return !parentTaskIDs.contains(draft.taskID)
            }
        }
    }

    /// Computes exact effective window `[effectiveStart, effectiveEnd)` for a
    /// commitment confirmed at `confirmedAt` within `week` of `cycle`.
    /// - Mid-week activation or confirmation starts at `max(week.start, activatedAt, confirmedAt)`.
    /// - Pre-confirming next week (`confirmedAt < week.start`) starts at `week.start`.
    /// - Early cycle termination caps `effectiveEnd` at `endedEarlyAt`.
    package static func effectiveInterval(
        for week: GoalWeekWindow,
        cycle: GoalCycle,
        confirmedAt: Date
    ) -> (start: Date, endExclusive: Date) {
        let activated = cycle.activatedAt ?? week.start
        let start = max(week.start, max(activated, confirmedAt))
        return (start, cutoff(for: week, cycle: cycle))
    }

    /// Builds validated `GoalWeekCommitment` items for a week confirmation.
    package static func buildCommitments(
        cycle: GoalCycle,
        weekIndex: Int,
        drafts: [GoalCommitmentDraftItem],
        existingCommitments: [GoalWeekCommitment],
        goalsByID: [UUID: GoalItem],
        tasksByID: [UUID: GoalTaskSnapshot],
        confirmedAt: Date,
        isExtraAddition: Bool = false
    ) throws -> [GoalWeekCommitment] {
        guard !drafts.isEmpty else {
            throw GoalCyclePolicy.ValidationError(field: "本周承诺", message: "没有可确认的目标行动，不生成空承诺。")
        }
        let windows = try GoalCycleCalendar.windows(for: cycle)
        guard let week = windows.first(where: { $0.index == weekIndex && !$0.isReviewWeek }) else {
            throw GoalCyclePolicy.ValidationError(field: "承诺周", message: "只能为周期执行周确认承诺，复盘周不计入执行分母。")
        }
        try GoalCyclePolicy.validateDate(confirmedAt, field: "确认时间")
        let bounds = effectiveInterval(for: week, cycle: cycle, confirmedAt: confirmedAt)
        let zone = try GoalCyclePolicy.validateTimeZone(cycle.timeZoneID)
        let calendar = GoalCycleCalendar.calendar(in: zone)
        guard cycle.status.occupiesPrimarySlot, bounds.start < bounds.endExclusive,
              let previousMonday = calendar.date(byAdding: .weekOfYear, value: -1, to: week.start),
              confirmedAt >= previousMonday else {
            throw Invalid(field: "承诺周", message: "仅可为本周或下周尚未截止的执行周确认承诺。")
        }
        let weekExisting = existingCommitments.filter { $0.cycleID == cycle.id && $0.weekIndex == weekIndex }
        guard weekExisting.count <= GoalCyclePolicy.maxCommitmentsPerWeek,
              drafts.count <= GoalCyclePolicy.maxCommitmentsPerWeek - weekExisting.count,
              Set(drafts.map(\.id)).count == drafts.count else {
            throw Invalid(field: "周承诺", message: "承诺条目重复或超过每周上限。")
        }
        let hasBaseline = weekExisting.contains(where: \.countsInDenominator)
        guard hasBaseline || !isExtraAddition else {
            throw Invalid(field: "周承诺", message: "本周尚未确认，不能直接追加额外贡献。")
        }
        let additional = isExtraAddition || (hasBaseline && confirmedAt >= week.start)
        let conflicts = detectConflicts(drafts: drafts, existingCommitments: weekExisting, tasksByID: tasksByID)
        if let firstConflict = conflicts.first {
            throw GoalCyclePolicy.ValidationError(field: "承诺冲突", message: firstConflict.message)
        }
        var built = [GoalWeekCommitment]()
        built.reserveCapacity(drafts.count)
        for draft in drafts {
            guard let goal = goalsByID[draft.goalID], goal.id == draft.goalID,
                  goal.cycleID == cycle.id, goal.status.acceptsNewRecommendations else {
                throw GoalCyclePolicy.ValidationError(field: "目标归属", message: "承诺引用的目标不存在或不属于当前周期。")
            }
            try draft.condition.validate()
            let item = GoalWeekCommitment(
                cycleID: cycle.id,
                weekIndex: weekIndex,
                weekKey: week.weekKey,
                goalID: goal.id,
                goalVersion: goal.version,
                taskID: draft.taskID,
                reviewIdentity: draft.reviewIdentity,
                origin: draft.origin,
                remoteID: draft.remoteID,
                repeatSeriesID: draft.repeatSeriesID,
                condition: draft.condition,
                confirmedAt: confirmedAt,
                effectiveStart: bounds.start,
                effectiveEnd: bounds.endExclusive,
                cycleTimeZoneID: cycle.timeZoneID,
                version: 1,
                status: .active,
                isExtraAddition: additional
            )
            try item.validate(executionWeeks: cycle.executionWeeks)
            built.append(item)
        }
        return built
    }

    /// Evaluates one week's commitments (either live provisional or immutable settled).
    /// Respects authorization shrinkage (D05): if any denominator commitment is
    /// restricted under current scope, suppresses restricted details and refuses
    /// to emit an inferable full score.
    package static func evaluateWeek(
        cycle: GoalCycle,
        weekIndex: Int,
        commitments: [GoalWeekCommitment],
        settlement: GoalWeekSettlement?,
        tasks: [GoalTaskSnapshot],
        now: Date
    ) throws -> GoalWeekExecutionSummary {
        let windows = try GoalCycleCalendar.windows(for: cycle)
        guard let week = windows.first(where: { $0.index == weekIndex && !$0.isReviewWeek }) else {
            throw GoalCyclePolicy.ValidationError(field: "周次", message: "指定周次不在周期执行周范围内。")
        }

        return try evaluate(cycle: cycle, week: week, commitments: commitments, settlement: settlement, tasks: tasks, now: now)
    }

    private static func evaluate(
        cycle: GoalCycle, week: GoalWeekWindow, commitments: [GoalWeekCommitment],
        settlement: GoalWeekSettlement?, tasks: [GoalTaskSnapshot], now: Date
    ) throws -> GoalWeekExecutionSummary {
        let weekIndex = week.index
        let deadline = cutoff(for: week, cycle: cycle)
        let start = max(week.start, cycle.activatedAt ?? week.start)
        let weekCommitments = commitments.filter {
            $0.cycleID == cycle.id && $0.weekIndex == weekIndex && $0.effectiveStart < deadline
        }
        let denominatorCommitments = weekCommitments.filter(\.countsInDenominator)
        let extraAdditions = weekCommitments.filter(\.isExtraAddition)
        var tasksByReviewID = [Occurrence: GoalTaskSnapshot]()
        for task in tasks {
            let key = Occurrence(origin: task.origin, identity: task.reviewIdentity)
            if let previous = tasksByReviewID[key] {
                // An ambiguous instance cannot be resolved by input order.
                guard previous == task else {
                    throw Invalid(field: "执行实例", message: "同一执行实例有多份不同记录，请刷新核对。")
                }
            } else {
                tasksByReviewID[key] = task
            }
        }

        // Suppress the whole readout on authorization failure. Even the
        // commitment objects can contain stage evidence and private notes.
        func hidden() -> GoalWeekExecutionSummary {
            GoalWeekExecutionSummary(
                cycleID: cycle.id, weekIndex: weekIndex, weekKey: week.weekKey,
                effectiveStart: nil, effectiveEnd: nil,
                state: .restricted(notice: GoalCyclePolicy.restrictedSummaryNotice),
                items: [], extraCompletedTaskIDs: [], extraAdditionCommitments: [],
                isSettled: settlement != nil, hasRestrictedItems: true,
                clearedRemoteEvidence: settlement?.clearedRemoteEvidence ?? false
            )
        }
        var seenExtras = Set<UUID>()
        let extraDoneIDs = tasks.compactMap { task -> UUID? in
            guard !task.isRestrictedByScope, task.isVisibleInCurrentScope, !task.isMissing, !task.isCancelled,
                  !task.repeatSkipped, task.isExtra, task.isCompleted, let completed = task.completedAt,
                  completed >= start, completed < deadline, completed <= now,
                  seenExtras.insert(task.id).inserted else { return nil }
            return task.id
        }
        // Additional contributions remain live, including after the original
        // denominator is frozen. They never enter the settlement.
        let extraEvals = extraAdditions.map {
            evaluateSingleCommitment($0, tasks: tasks, tasksByReviewID: tasksByReviewID, now: now, cutoff: deadline)
        }
        if extraEvals.contains(where: { $0.verdict == .restricted }) { return hidden() }

        // Case 1: Settled week — immutable historical facts take priority over live reopen/move/rename (B07 / C08 / D09),
        // EXCEPT authorization shrinkage still takes precedence over historical display (Section 14 / D05).
        if let settlement {
            guard settlement.cycleID == cycle.id, settlement.weekIndex == weekIndex,
                  settlement.weekKey == week.weekKey else {
                throw Invalid(field: "周结算", message: "结算与所选的周期或执行周不一致。")
            }
            var evals = [GoalCommitmentEvaluation]()
            for record in settlement.records {
                let matchingCommit = denominatorCommitments.first(where: { $0.id == record.commitmentID })
                    ?? GoalWeekCommitment(
                        id: record.commitmentID,
                        cycleID: settlement.cycleID,
                        weekIndex: settlement.weekIndex,
                        weekKey: settlement.weekKey,
                        goalID: record.goalID,
                        goalVersion: 1,
                        taskID: record.taskID,
                        reviewIdentity: record.reviewIdentity,
                        origin: record.origin,
                        remoteID: record.remoteID,
                        condition: .taskCompletion,
                        confirmedAt: settlement.effectiveStart,
                        effectiveStart: settlement.effectiveStart,
                        effectiveEnd: settlement.effectiveEnd,
                        cycleTimeZoneID: cycle.timeZoneID
                    )
                let lookupKey = Occurrence(origin: record.origin, identity: record.reviewIdentity)
                guard record.verdict != .restricted, let visible = tasksByReviewID[lookupKey],
                      !visible.isRestrictedByScope, visible.isVisibleInCurrentScope,
                      canReadEvidence(matchingCommit, for: visible) else { return hidden() }
                if case .repeatCount = matchingCommit.condition, let series = matchingCommit.repeatSeriesID,
                   tasks.contains(where: { $0.repeatSeriesID == series && $0.origin == record.origin &&
                           ($0.isRestrictedByScope || !$0.isVisibleInCurrentScope) }) {
                    return hidden()
                }
                // Check subsequent post-settlement status (e.g. reopened after settlement) without altering historical score!
                var subsequent: String?
                if visible.isMissing {
                    subsequent = "原任务后续失联（不改已结算事实）"
                } else if matchingCommit.condition == .taskCompletion {
                    if record.verdict == .fulfilled && !visible.isCompleted {
                        subsequent = "结算后已重开（历史结算保持已兑现）"
                    } else if record.verdict == .missed && visible.isCompleted {
                        subsequent = "后续已完成（归入后续进展，不改原周分）"
                    }
                }
                evals.append(GoalCommitmentEvaluation(
                    commitment: matchingCommit,
                    verdict: record.verdict,
                    isProvisional: false,
                    occurredAt: record.occurredAt,
                    actualCount: record.actualCount,
                    targetCount: record.targetCount,
                    subsequentStatusNote: subsequent,
                    evidenceNote: visible.isMissing ? "原任务已失联，历史证据暂不显示。" : record.evidenceNote
                ))
            }

            let state: GoalWeekReadoutState
            if evals.isEmpty {
                state = .uncommitted
            } else {
                let fulfilled = evals.filter { $0.verdict == .fulfilled }.count
                let unknown = evals.filter { $0.verdict == .unknown }.count
                state = unknown > 0
                    ? .pendingVerification(fulfilled: fulfilled, total: evals.count, unknownCount: unknown)
                    : .settled(fulfilled: fulfilled, total: evals.count)
            }

            return GoalWeekExecutionSummary(
                cycleID: cycle.id,
                weekIndex: weekIndex,
                weekKey: week.weekKey,
                effectiveStart: settlement.effectiveStart,
                effectiveEnd: settlement.effectiveEnd,
                state: state,
                items: evals,
                extraCompletedTaskIDs: extraDoneIDs,
                extraAdditionCommitments: extraEvals,
                isSettled: true,
                hasRestrictedItems: false,
                clearedRemoteEvidence: settlement.clearedRemoteEvidence
            )
        }

        // Case 2: No commitments confirmed for this week -> display "—" (B03).
        if denominatorCommitments.isEmpty {
            return GoalWeekExecutionSummary(
                cycleID: cycle.id,
                weekIndex: weekIndex,
                weekKey: week.weekKey,
                effectiveStart: nil,
                effectiveEnd: nil,
                state: .uncommitted,
                items: [],
                extraCompletedTaskIDs: extraDoneIDs,
                extraAdditionCommitments: extraEvals,
                isSettled: false,
                hasRestrictedItems: false,
                clearedRemoteEvidence: false
            )
        }

        // Case 3: Unsettled week — live provisional evaluation.
        var evals = [GoalCommitmentEvaluation]()
        for commitment in denominatorCommitments {
            let itemEval = evaluateSingleCommitment(
                commitment,
                tasks: tasks,
                tasksByReviewID: tasksByReviewID,
                now: now,
                cutoff: deadline
            )
            if itemEval.verdict == .restricted { return hidden() }
            evals.append(itemEval)
        }
        let fulfilled = evals.filter { $0.verdict == .fulfilled }.count
        let unknown = evals.filter { $0.verdict == .unknown }.count
        let state: GoalWeekReadoutState = unknown > 0
            ? .pendingVerification(fulfilled: fulfilled, total: evals.count, unknownCount: unknown)
            : .provisional(fulfilled: fulfilled, total: evals.count)
        let earliestStart = denominatorCommitments.map(\.effectiveStart).min()
        return GoalWeekExecutionSummary(
            cycleID: cycle.id,
            weekIndex: weekIndex,
            weekKey: week.weekKey,
            effectiveStart: earliestStart,
            effectiveEnd: deadline,
            state: state,
            items: evals,
            extraCompletedTaskIDs: extraDoneIDs,
            extraAdditionCommitments: extraEvals,
            isSettled: false,
            hasRestrictedItems: false,
            clearedRemoteEvidence: false
        )
    }

    private static func canReadEvidence(_ commitment: GoalWeekCommitment, for task: GoalTaskSnapshot) -> Bool {
        commitment.stageDeliveries.allSatisfy { evidence in
            if evidence.sourceOrigin == .omniFocus && !task.omniEnabled { return false }
            if let key = evidence.documentKey {
                return task.mountedLibraryIDs?.contains(key.library) == true
            }
            return true
        }
    }

    private static func evaluateSingleCommitment(
        _ commitment: GoalWeekCommitment,
        tasks: [GoalTaskSnapshot],
        tasksByReviewID: [Occurrence: GoalTaskSnapshot],
        now: Date,
        cutoff: Date
    ) -> GoalCommitmentEvaluation {
        let lookupKey = Occurrence(origin: commitment.origin, identity: commitment.reviewIdentity)
        let task = tasksByReviewID[lookupKey]
        let end = min(commitment.effectiveEnd, cutoff)
        // A series may still have authoritative snapshots after its first
        // instance rolls forward. For all other conditions, absence of the
        // permission-bearing snapshot is distinct from explicit isMissing.
        var visible = task
        if visible == nil, case .repeatCount = commitment.condition, let series = commitment.repeatSeriesID {
            visible = tasks.first { $0.origin == commitment.origin && $0.repeatSeriesID == series }
        }
        guard let visible, !visible.isRestrictedByScope, visible.isVisibleInCurrentScope,
              canReadEvidence(commitment, for: visible) else {
            return GoalCommitmentEvaluation(
                commitment: commitment,
                verdict: .restricted,
                isProvisional: true,
                occurredAt: nil,
                actualCount: nil,
                targetCount: nil,
                subsequentStatusNote: nil,
                evidenceNote: "权限受限，明细已隐藏"
            )
        }

        if visible.isMissing {
            return GoalCommitmentEvaluation(
                commitment: commitment, verdict: .unknown, isProvisional: true, occurredAt: nil,
                actualCount: nil, targetCount: nil, subsequentStatusNote: "原执行实例失联，待人工核对",
                evidenceNote: "任务副本失联，同名新任务不会自动接管"
            )
        }
        switch commitment.condition {
        case .taskCompletion:
            let task = visible
            if task.isCancelled || task.repeatSkipped {
                return GoalCommitmentEvaluation(
                    commitment: commitment,
                    verdict: .missed,
                    isProvisional: true,
                    occurredAt: nil,
                    actualCount: nil,
                    targetCount: nil,
                    subsequentStatusNote: task.repeatSkipped ? "本期已跳过（不计完成）" : "任务已取消",
                    evidenceNote: "保留在原周分母中"
                )
            }
            if task.isCompleted {
                // A later snapshot can include next week's completion. As of
                // this read it is neither an event nor an uncertainty in this week.
                if let doneAt = task.completedAt, doneAt > now, doneAt >= end {
                    return GoalCommitmentEvaluation(
                        commitment: commitment, verdict: .missed, isProvisional: true,
                        occurredAt: nil, actualCount: .zero, targetCount: 1, subsequentStatusNote: nil,
                        evidenceNote: "截至核对时，本周有效区间内没有完成记录"
                    )
                }
                guard let doneAt = task.completedAt, doneAt <= now else {
                    return GoalCommitmentEvaluation(
                        commitment: commitment,
                        verdict: .unknown,
                        isProvisional: true,
                        occurredAt: nil,
                        actualCount: nil,
                        targetCount: nil,
                        subsequentStatusNote: nil,
                        evidenceNote: "缺少可靠完成日期，待核对"
                    )
                }
                // Half-open window [effectiveStart, effectiveEnd).
                // Completing at next Monday 00:00:00 does NOT count for the prior week (B06).
                if doneAt >= commitment.effectiveStart && doneAt < end {
                    return GoalCommitmentEvaluation(
                        commitment: commitment,
                        verdict: .fulfilled,
                        isProvisional: true,
                        occurredAt: doneAt,
                        actualCount: 1,
                        targetCount: 1,
                        subsequentStatusNote: nil,
                        evidenceNote: "原执行实例已在有效周界内完成"
                    )
                } else if doneAt >= end {
                    return GoalCommitmentEvaluation(
                        commitment: commitment,
                        verdict: .missed,
                        isProvisional: true,
                        occurredAt: doneAt,
                        actualCount: 0,
                        targetCount: 1,
                        subsequentStatusNote: "于下周或截止后完成（计入后续进展）",
                        evidenceNote: "完成时刻不在本周有效区间内"
                    )
                } else {
                    return GoalCommitmentEvaluation(
                        commitment: commitment,
                        verdict: .missed,
                        isProvisional: true,
                        occurredAt: doneAt,
                        actualCount: 0,
                        targetCount: 1,
                        subsequentStatusNote: "提前完成（早于本周起算时刻）",
                        evidenceNote: "早于起算时刻，单列不倒填"
                    )
                }
            }
            return GoalCommitmentEvaluation(
                commitment: commitment,
                verdict: .missed,
                isProvisional: true,
                occurredAt: nil,
                actualCount: 0,
                targetCount: 1,
                subsequentStatusNote: nil,
                evidenceNote: "尚未完成"
            )

        case .stageDelivery(let criteria, let requiresEvidence):
            let validDeliveries = commitment.stageDeliveries.filter { delivery in
                let inWindow = delivery.occurredAt >= commitment.effectiveStart &&
                    delivery.occurredAt < end &&
                    delivery.occurredAt <= now && delivery.recordedAt <= now
                let evidenceOK = !requiresEvidence || delivery.documentKey != nil || !delivery.summary.clean.isEmpty
                return inWindow && delivery.verdict == .passed && evidenceOK
            }
            if let hit = validDeliveries.last {
                return GoalCommitmentEvaluation(
                    commitment: commitment,
                    verdict: .fulfilled,
                    isProvisional: true,
                    occurredAt: hit.occurredAt,
                    actualCount: 1,
                    targetCount: 1,
                    subsequentStatusNote: nil,
                    evidenceNote: "阶段交付已核验：\(hit.summary)"
                )
            }
            let hasPending = commitment.stageDeliveries.contains {
                $0.verdict == .pendingVerification && $0.occurredAt >= commitment.effectiveStart &&
                $0.occurredAt < end && $0.occurredAt <= now && $0.recordedAt <= now
            }
            return GoalCommitmentEvaluation(
                commitment: commitment,
                verdict: hasPending ? .unknown : .missed,
                isProvisional: true,
                occurredAt: nil,
                actualCount: 0,
                targetCount: 1,
                subsequentStatusNote: nil,
                evidenceNote: hasPending ? "阶段交付待验收：\(criteria)" : "尚未交付阶段成果：\(criteria)"
            )

        case .repeatCount(let target):
            // Count distinct completed non-skipped execution instances in the same series within [effectiveStart, effectiveEnd).
            guard let seriesID = commitment.repeatSeriesID else {
                return GoalCommitmentEvaluation(
                    commitment: commitment, verdict: .unknown, isProvisional: true,
                    occurredAt: nil, actualCount: nil, targetCount: target, subsequentStatusNote: nil,
                    evidenceNote: "未找到可核对的重复系列。"
                )
            }
            var distinctInstances = Set<UUID>()
            var latestCompletion: Date?
            var hasRestrictedSeriesItem = false
            for candidate in tasks {
                guard candidate.repeatSeriesID == seriesID, candidate.origin == commitment.origin else { continue }
                if candidate.isRestrictedByScope || !candidate.isVisibleInCurrentScope {
                    hasRestrictedSeriesItem = true
                    continue
                }
                guard !candidate.isMissing, !candidate.isCancelled, !candidate.repeatSkipped,
                      candidate.isCompleted, let doneAt = candidate.completedAt,
                      doneAt >= commitment.effectiveStart, doneAt < end, doneAt <= now else { continue }
                if distinctInstances.insert(candidate.reviewIdentity).inserted {
                    latestCompletion = max(doneAt, latestCompletion ?? doneAt)
                }
            }
            if hasRestrictedSeriesItem {
                return GoalCommitmentEvaluation(
                    commitment: commitment,
                    verdict: .restricted,
                    isProvisional: true,
                    occurredAt: nil,
                    actualCount: nil,
                    targetCount: target,
                    subsequentStatusNote: nil,
                    evidenceNote: "重复系列部分记录受限，无法完整核对"
                )
            }
            let actual = distinctInstances.count
            // 2/3 -> 0 fulfilled; 3/3 -> 1 fulfilled; 4/3 -> still 1 fulfilled (B10).
            let fulfilled = actual >= target
            return GoalCommitmentEvaluation(
                commitment: commitment,
                verdict: fulfilled ? .fulfilled : .missed,
                isProvisional: true,
                occurredAt: fulfilled ? latestCompletion : nil,
                actualCount: actual,
                targetCount: target,
                subsequentStatusNote: actual > target ? "超额完成 \(actual)/\(target) 次（本承诺计 1 项）" : nil,
                evidenceNote: "本周完成 \(actual)/\(target) 次"
            )
        }
    }

    /// Creates an immutable `GoalWeekSettlement` snapshot from the evaluated week.
    package static func createSettlement(
        cycle: GoalCycle,
        weekIndex: Int,
        commitments: [GoalWeekCommitment],
        tasks: [GoalTaskSnapshot],
        decisions: [GoalReviewDecision] = [],
        reviewNote: String = "",
        manualOverrides: [UUID: (verdict: GoalSettlementVerdict, reason: String)] = [:],
        settledAt: Date
    ) throws -> GoalWeekSettlement {
        try GoalCyclePolicy.validateDate(settledAt, field: "结算时间")
        let windows = try GoalCycleCalendar.windows(for: cycle)
        guard let week = windows.first(where: { $0.index == weekIndex && !$0.isReviewWeek }),
              cycle.status != .draft, cycle.status != .archived else {
            throw Invalid(field: "结算周", message: "请选择可以结算的有效执行周。")
        }
        let effectiveEnd = cutoff(for: week, cycle: cycle)
        guard settledAt >= effectiveEnd else {
            throw Invalid(field: "结算周", message: "本周尚未截止，目前只能查看暂计进度。")
        }
        let preview = try evaluate(
            cycle: cycle,
            week: week,
            commitments: commitments,
            settlement: nil,
            tasks: tasks,
            now: settledAt
        )
        guard !preview.hasRestrictedItems else {
            throw GoalCyclePolicy.ValidationError(field: "周结算", message: GoalCyclePolicy.restrictedSummaryNotice)
        }
        guard !preview.items.isEmpty else {
            throw GoalCyclePolicy.ValidationError(field: "周结算", message: "本周没有已确认的目标承诺，无需结算。")
        }
        guard let effectiveStart = preview.effectiveStart, effectiveStart < effectiveEnd,
              Set(manualOverrides.keys).isSubset(of: Set(preview.items.map(\.id))),
              !manualOverrides.values.contains(where: { $0.verdict == .restricted }) else {
            throw Invalid(field: "周结算", message: "本周有效区间或人工核验条目无效，请刷新后再核对。")
        }
        var records = [GoalCommitmentSettlementRecord]()
        records.reserveCapacity(preview.items.count)
        for eval in preview.items {
            var verdict = eval.verdict
            var manualReason: String?
            if let override = manualOverrides[eval.commitment.id] {
                let clean = try GoalCyclePolicy.validateSingleLine(override.reason, field: "人工核验理由", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
                verdict = override.verdict
                manualReason = clean
            }
            records.append(GoalCommitmentSettlementRecord(
                commitmentID: eval.commitment.id,
                goalID: eval.commitment.goalID,
                taskID: eval.commitment.taskID,
                reviewIdentity: eval.commitment.reviewIdentity,
                origin: eval.commitment.origin,
                remoteID: eval.commitment.remoteID,
                verdict: verdict,
                occurredAt: eval.occurredAt,
                actualCount: eval.actualCount,
                targetCount: eval.targetCount,
                evidenceNote: eval.evidenceNote,
                manualReason: manualReason
            ))
        }
        let settlement = GoalWeekSettlement(
            cycleID: cycle.id,
            weekIndex: weekIndex,
            weekKey: week.weekKey,
            settledAt: settledAt,
            effectiveStart: effectiveStart,
            effectiveEnd: effectiveEnd,
            version: 1,
            records: records,
            revisions: [],
            decisions: decisions,
            clearedRemoteEvidence: false,
            reviewNote: reviewNote
        )
        let zone = try GoalCyclePolicy.validateTimeZone(cycle.timeZoneID)
        try settlement.validate(executionWeeks: cycle.executionWeeks, zone: zone)
        return settlement
    }

    /// Appends an auditable revision to an already settled week without erasing
    /// the prior version (Section 10 / D09).
    package static func reviseSettlement(
        _ settlement: GoalWeekSettlement,
        commitmentID: UUID,
        newVerdict: GoalSettlementVerdict,
        reason: String,
        revisedAt: Date,
        cycle: GoalCycle
    ) throws -> GoalWeekSettlement {
        let cleanReason = try GoalCyclePolicy.validateSingleLine(reason, field: "修订理由", limit: GoalCyclePolicy.maxShortText, allowEmpty: false)
        guard let idx = settlement.records.firstIndex(where: { $0.commitmentID == commitmentID }) else {
            throw GoalCyclePolicy.ValidationError(field: "结算记录", message: "未找到要修订的承诺结算条目。")
        }
        var next = settlement
        let previousVerdict = next.records[idx].verdict
        guard revisedAt >= settlement.settledAt, settlement.cycleID == cycle.id,
              settlement.version < Int.max, settlement.revisions.count < GoalCyclePolicy.maxSettlementRevisionsPerWeek,
              newVerdict != .restricted else {
            throw Invalid(field: "结算修订", message: "修订时间、版本或核验结果无效。")
        }
        let nextVersion = next.version + 1
        let rev = GoalSettlementRevision(
            commitmentID: commitmentID,
            version: nextVersion,
            revisedAt: revisedAt,
            previousVerdict: previousVerdict,
            newVerdict: newVerdict,
            reason: cleanReason
        )
        next.records[idx].verdict = newVerdict
        next.records[idx].manualReason = cleanReason
        next.version = nextVersion
        next.revisions.append(rev)
        let zone = try GoalCyclePolicy.validateTimeZone(cycle.timeZoneID)
        try next.validate(executionWeeks: cycle.executionWeeks, zone: zone)
        return next
    }

    /// Match the planner's dated session semantics. Carry fractional seconds
    /// over pauses and measure both sides of a split from the same origin.
    private static func seconds(_ sessions: [[DateInterval]], from start: Date, to end: Date) throws -> Int {
        guard start < end else { return 0 }
        let unit = Units.millisecondsPerSecond
        func tick(_ instant: Date) throws -> Int {
            let timestamp = instant.timeIntervalSinceReferenceDate * Double(unit)
            guard let value = Int(exactly: timestamp.rounded()),
                  value > Int.min / 2, value < Int.max / 2 - unit else {
                throw Invalid(field: "工时", message: "计时时刻无效。")
            }
            return value
        }
        let lower = try tick(start)
        let upper = try tick(end)
        var total = 0
        for session in sessions {
            var carry = 0
            for span in session {
                let origin = try tick(span.start)
                let last = try tick(span.end)
                guard origin < last else { throw Invalid(field: "工时", message: "计时区间必须大于零。") }
                if origin < upper && last > lower {
                    let firstSecond = (max(lower, origin) - origin + carry) / unit
                    let lastSecond = (min(upper, last) - origin + carry) / unit
                    try accumulate(lastSecond - firstSecond, into: &total)
                }
                carry = (last - origin + carry) % unit
            }
        }
        return total
    }

    private static func accumulate(_ duration: Int, into sum: inout Int) throws {
        let (updated, overflow) = sum.addingReportingOverflow(duration)
        guard duration >= 0, !overflow else {
            throw Invalid(field: "周投入", message: "时长或改期次数超出支持范围。")
        }
        sum = updated
    }

    /// The weekly panel and cycle report must use the same attribution. Count
    /// each execution once and convert to minutes only after summing seconds.
    package static func weeklyEffort(
        cycle: GoalCycle, week: GoalWeekWindow, tasks: [GoalTaskSnapshot], links: [GoalTaskLink], now: Date
    ) throws -> (totalMinutes: Int, minutesByGoal: [UUID: Int], moveEvents: Int) {
        let start = max(week.start, cycle.activatedAt ?? week.start)
        let end = min(now, cutoff(for: week, cycle: cycle))
        guard !week.isReviewWeek, start < end else { return (0, [:], 0) }
        let primary = Dictionary(grouping: links.filter {
            $0.cycleID == cycle.id && $0.isPrimaryGoal && $0.linkedAt < end &&
            ($0.unlinkedAt.map { $0 > start } ?? true)
        }, by: { Occurrence(origin: $0.origin, identity: $0.reviewIdentity) })
        var seen = Set<Occurrence>()
        var goalSeconds = [UUID: Int]()
        var total = 0
        var moves = 0
        for task in tasks where !task.isRestrictedByScope && task.isVisibleInCurrentScope && !task.isMissing {
            let key = Occurrence(origin: task.origin, identity: task.reviewIdentity)
            guard seen.insert(key).inserted else { continue }
            try accumulate(task.moveEventsInWeek, into: &moves)
            guard task.actualSecondsInWeek != 0 else { continue }
            guard task.actualSecondsInWeek > 0,
                  Double(task.actualSecondsInWeek) <= week.endExclusive.timeIntervalSince(week.start).rounded(.up) else {
                throw Invalid(field: "周投入", message: "单项计时超过本周可用时长。")
            }
            let timed = !task.workSessions.isEmpty
            let actual = timed ? try seconds(task.workSessions, from: start, to: end) : task.actualSecondsInWeek
            guard actual <= task.actualSecondsInWeek else {
                throw Invalid(field: "周投入", message: "计时时段与本周工时不符。")
            }
            try accumulate(actual, into: &total)
            guard actual > 0, let history = primary[key] else { continue }
            // Without dates, a single owner is the only unambiguous case.
            if !timed {
                if let only = history.first, history.count == 1 {
                    try accumulate(actual, into: &goalSeconds[only.goalID, default: 0])
                }
                continue
            }
            var previousEnd = start
            for link in history.sorted(by: { $0.linkedAt < $1.linkedAt }) {
                let from = max(start, link.linkedAt)
                let to = min(end, link.unlinkedAt ?? end)
                guard from < to else { continue }
                guard from >= previousEnd else {
                    throw Invalid(field: "主目标", message: "任务主归属时段重叠，请先核对关联。")
                }
                let contribution = try seconds(task.workSessions, from: from, to: to)
                if contribution > 0 {
                    try accumulate(contribution, into: &goalSeconds[link.goalID, default: 0])
                }
                previousEnd = to
            }
        }
        return (total / Units.secondsPerMinute, goalSeconds.mapValues { $0 / Units.secondsPerMinute }, moves)
    }

    package static func restrictedAggregate(for cycle: GoalCycle) -> GoalCycleExecutionAggregate {
        GoalCycleExecutionAggregate(
            cycleID: cycle.id, executionWeeks: cycle.executionWeeks, settledWeekCount: 0, unconfirmedWeekCount: 0,
            pendingVerificationWeekCount: 0, restrictedWeekCount: 0, totalFulfilled: 0, totalCommitted: 0,
            aggregateRatio: nil, aggregateRateText: "无法完整核对", isCompleteCoverage: false,
            hasRestrictedSuppression: true, points: []
        )
    }

    /// Fixed-interval cycle aggregation across execution weeks `1...executionWeeks`.
    /// Review week (week 13) NEVER enters the denominator.
    /// Aggregate score = sum(fulfilled) / sum(committed) across settled weeks;
    /// NEVER averages weekly percentages (C07 / C08).
    package static func aggregateCycle(
        cycle: GoalCycle,
        commitments: [GoalWeekCommitment],
        settlements: [GoalWeekSettlement],
        links: [GoalTaskLink],
        weeklyTasksByIndex: [Int: [GoalTaskSnapshot]],
        now: Date
    ) throws -> GoalCycleExecutionAggregate {
        let execWindows = try GoalCycleCalendar.windows(for: cycle).filter { !$0.isReviewWeek }
        var settlementsByWeek = [Int: GoalWeekSettlement]()
        for settlement in settlements where settlement.cycleID == cycle.id {
            guard settlementsByWeek.updateValue(settlement, forKey: settlement.weekIndex) == nil else {
                throw Invalid(field: "周结算", message: "同一周存在多份结算记录。")
            }
        }
        var points = [GoalCycleWeekPoint]()
        var settledCount = 0
        var unconfirmedCount = 0
        var pendingCount = 0
        var totalFulfilled = 0
        var totalCommitted = 0

        for win in execWindows {
            let tasks = weeklyTasksByIndex[win.index] ?? []
            try Task.checkCancellation()
            let summary = try evaluate(
                cycle: cycle,
                week: win,
                commitments: commitments,
                settlement: settlementsByWeek[win.index],
                tasks: tasks,
                now: now
            )

            let coverage: GoalCycleWeekPoint.CoverageState
            var fulfilled: Int?
            var total: Int?
            var ratePercent: Double?

            switch summary.state {
            case .settled(let f, let t):
                coverage = .settled
                fulfilled = f
                total = t
                ratePercent = t > 0 ? Double(f) / Double(t) * 100.0 : nil
                settledCount += 1
                totalFulfilled += f
                totalCommitted += t
            case .provisional(let f, let t):
                coverage = .provisional
                fulfilled = f
                total = t
                ratePercent = t > 0 ? Double(f) / Double(t) * 100.0 : nil
                pendingCount += 1
            case .uncommitted:
                coverage = .unconfirmed
                unconfirmedCount += 1
            case .pendingVerification(let f, let t, _):
                coverage = .pendingVerification
                fulfilled = f
                total = t
                pendingCount += 1
            case .restricted:
                return restrictedAggregate(for: cycle)
            }

            let effort = try weeklyEffort(cycle: cycle, week: win, tasks: tasks, links: links, now: now)
            points.append(GoalCycleWeekPoint(
                weekIndex: win.index,
                weekKey: win.weekKey,
                coverage: coverage,
                fulfilled: fulfilled,
                total: total,
                ratePercent: ratePercent,
                goalActualMinutesByGoalID: effort.minutesByGoal,
                totalActualMinutes: effort.totalMinutes,
                extraCompletedCount: summary.extraCompletedTaskIDs.count,
                moveEventCount: effort.moveEvents,
                moveCountExact: true
            ))
        }

        let ratio: Double?
        let rateText: String
        if totalCommitted > 0 {
            let r = Double(totalFulfilled) / Double(totalCommitted)
            ratio = r
            rateText = GoalMetricFormat.percent(ratio: r)
        } else {
            ratio = nil
            rateText = GoalCyclePolicy.uncommittedMark
        }

        let isComplete = settledCount == cycle.executionWeeks &&
            unconfirmedCount == 0 && pendingCount == 0

        return GoalCycleExecutionAggregate(
            cycleID: cycle.id,
            executionWeeks: cycle.executionWeeks,
            settledWeekCount: settledCount,
            unconfirmedWeekCount: unconfirmedCount,
            pendingVerificationWeekCount: pendingCount,
            restrictedWeekCount: 0,
            totalFulfilled: totalFulfilled,
            totalCommitted: totalCommitted,
            aggregateRatio: ratio,
            aggregateRateText: rateText,
            isCompleteCoverage: isComplete,
            hasRestrictedSuppression: false,
            points: points
        )
    }

    /// Generates evidence-backed prompts for weekly review (Section 11).
    /// Never attributes gaps automatically to efficiency or infers zero progress from missing data.
    package static func reviewPrompts(
        goals: [GoalItem],
        evaluations: [UUID: GoalEvaluation],
        weekSummary: GoalWeekExecutionSummary,
        unscheduledCommitmentTaskCountByGoal: [UUID: Int],
        goalActualMinutesByGoal: [UUID: Int],
        missingMaterialCountByGoal: [UUID: Int],
        currentWeekIndex: Int
    ) -> [GoalReviewPrompt] {
        var prompts = [GoalReviewPrompt]()
        for goal in goals where goal.status == .active {
            guard let eval = evaluations[goal.id] else { continue }
            // 1. Upcoming milestone + unscheduled key commitments
            if let stage = eval.nextStageExpectation,
               stage.milestone.weekIndex <= currentWeekIndex + 1,
               let unscheduled = unscheduledCommitmentTaskCountByGoal[goal.id], unscheduled > 0 {
                prompts.append(GoalReviewPrompt(
                    kind: .upcomingMilestoneUnscheduled,
                    goalID: goal.id,
                    title: "阶段节点临近，仍有未排期关键行动",
                    detail: "第 \(stage.milestone.weekIndex) 周节点「\(stage.milestone.title)」临近，尚有 \(unscheduled) 项关键行动未排足时间。",
                    suggestedAction: "打开查找空档或周时间网格安排"
                ))
            }

            // 2. All commitments fulfilled for this goal this week, yet metric due & unchanged
            let goalCommits = weekSummary.items.filter { $0.commitment.goalID == goal.id }
            if !goalCommits.isEmpty,
               goalCommits.allSatisfy({ $0.verdict == .fulfilled }),
               let stage = eval.nextStageExpectation, stage.isDueThisWeek,
               !eval.allRequiredMet {
                prompts.append(GoalReviewPrompt(
                    kind: .actionsDoneMetricFlat,
                    goalID: goal.id,
                    title: "本周承诺已完成，但阶段成果尚未达预期",
                    detail: "请核查是否存在结果滞后、验收证据尚未补齐或执行策略需要调整，不作效率归因。",
                    suggestedAction: "核对验收证据或决定继续/调整"
                ))
            }

            // 3. Effort recorded, yet required criteria/deliverables pending verification
            if (goalActualMinutesByGoal[goal.id] ?? 0) > 0 && eval.pendingDeliverableCount > 0 {
                prompts.append(GoalReviewPrompt(
                    kind: .effortSufficientCriteriaUnmet,
                    goalID: goal.id,
                    title: "已有投入，尚有 \(eval.pendingDeliverableCount) 项成果待验收",
                    detail: "验收条件尚未完全通过，可查看相关笔记并安排独立复核。",
                    suggestedAction: "打开待验收条目核对证据"
                ))
            }

            // 4. Missing observation / incomplete data / missing materials
            let missingMaterials = missingMaterialCountByGoal[goal.id] ?? 0
            if eval.primary.status == .unrecorded || eval.primary.isStale || missingMaterials > 0 {
                var reasons = [String]()
                if eval.primary.status == .unrecorded { reasons.append("尚无有效观测") }
                else if eval.primary.isStale { reasons.append("检查周观测已过期") }
                if missingMaterials > 0 { reasons.append("\(missingMaterials) 份关联资料失联") }
                prompts.append(GoalReviewPrompt(
                    kind: .insufficientEvidence,
                    goalID: goal.id,
                    title: "当前依据不完整",
                    detail: "\(reasons.joined(separator: "、"))。系统不会据此推断没有工作或成果为零。",
                    suggestedAction: "补充观测记录或重新关联资料"
                ))
            }
        }
        return prompts
    }
}
