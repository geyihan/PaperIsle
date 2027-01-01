import Foundation
import Testing
@testable import IslePlanning

@Suite("周承诺的时间、可见性与投入边界")
struct GoalSettlementBoundaryTests {
    private struct Week {
        let cycle: GoalCycle
        let goal: GoalItem
        let window: GoalWeekWindow

        init() throws {
            let zone = try #require(TimeZone(secondsFromGMT: 0))
            let key = "2027-01-04"
            let start = try GoalCycleCalendar.decodeMonday(key, in: zone)
            let cycle = GoalCycle(
                title: "周验收", timeZoneID: zone.identifier, startWeekKey: key,
                executionWeeks: 1, status: .active, activatedAt: start, checkpointWeeks: [],
                createdAt: start, updatedAt: start
            )
            self.cycle = cycle
            let windows = try GoalCycleCalendar.windows(for: cycle)
            self.window = try #require(windows.first)
            goal = GoalItem(
                cycleID: cycle.id, title: "交付", expectedOutcome: "完成一项", acceptanceCriteria: "核对记录",
                targetWeek: 1, primaryMetric: GoalMetric(name: "成果", kind: .count, unit: "项", targetCount: 1)
            )
        }

        func confirm(
            _ task: GoalTaskSnapshot, condition: GoalCommitmentCondition = .taskCompletion,
            prior: [GoalWeekCommitment] = [], at time: Date? = nil
        ) throws -> GoalWeekCommitment {
            let draft = GoalCommitmentDraftItem(
                goalID: goal.id, taskID: task.id, reviewIdentity: task.reviewIdentity,
                repeatSeriesID: task.repeatSeriesID, condition: condition
            )
            let result = try GoalSettlementEngine.buildCommitments(
                cycle: cycle, weekIndex: window.index, drafts: [draft], existingCommitments: prior,
                goalsByID: [goal.id: goal], tasksByID: [task.id: task], confirmedAt: time ?? window.start
            )
            return try #require(result.first)
        }

        func effort(tasks: [GoalTaskSnapshot], links: [GoalTaskLink]) throws -> GoalCycleWeekPoint {
            let result = try GoalSettlementEngine.aggregateCycle(
                cycle: cycle, commitments: [], settlements: [], links: links,
                weeklyTasksByIndex: [window.index: tasks], now: window.endExclusive
            )
            return try #require(result.points.first)
        }
    }

    @Test("未来快照不能倒填完成，截止以后的完成也不影响本周暂计")
    func futureCompletionDoesNotRewriteLiveWeek() throws {
        let week = try Week()
        let task = GoalTaskSnapshot(id: UUID())
        let commitment = try week.confirm(task)
        func summary(_ when: Date) throws -> GoalWeekExecutionSummary {
            let completed = GoalTaskSnapshot(id: task.id, isCompleted: true, completedAt: when)
            return try GoalSettlementEngine.evaluateWeek(
                cycle: week.cycle, weekIndex: week.window.index, commitments: [commitment],
                settlement: nil, tasks: [completed], now: week.window.start
            )
        }
        let outside = try summary(week.window.endExclusive)
        #expect(outside.state == .provisional(fulfilled: 0, total: 1))
        #expect(outside.items.first?.occurredAt == nil)
        let inside = try summary(week.window.start.addingTimeInterval(60))
        #expect(inside.state == .pendingVerification(fulfilled: 0, total: 1, unknownCount: 1))
    }

    @Test("缺少授权快照时不从已结算记录显示历史结果或证据")
    func hiddenSettlementWithoutCurrentSnapshot() throws {
        let week = try Week()
        let task = GoalTaskSnapshot(id: UUID())
        let commitment = try week.confirm(task)
        let completed = GoalTaskSnapshot(
            id: task.id, isCompleted: true, completedAt: week.window.start.addingTimeInterval(60)
        )
        let frozen = try GoalSettlementEngine.createSettlement(
            cycle: week.cycle, weekIndex: week.window.index, commitments: [commitment],
            tasks: [completed], settledAt: week.window.endExclusive
        )
        try #require(frozen.fulfilledCount == 1)
        let hidden: [[GoalTaskSnapshot]] = [[], [GoalTaskSnapshot(id: task.id, isVisibleInCurrentScope: false)]]
        for snapshots in hidden {
            let summary = try GoalSettlementEngine.evaluateWeek(
                cycle: week.cycle, weekIndex: week.window.index, commitments: [commitment],
                settlement: frozen, tasks: snapshots, now: week.window.endExclusive
            )
            #expect(summary.hasRestrictedItems)
            #expect(summary.state == .restricted(notice: GoalCyclePolicy.restrictedSummaryNotice))
            #expect(summary.items.isEmpty)
        }
    }

    @Test("有权查看但失联的实例仍待核对")
    func missingOccurrenceWithKnownAccess() throws {
        let week = try Week()
        let task = GoalTaskSnapshot(id: UUID())
        let commitment = try week.confirm(task)
        let summary = try GoalSettlementEngine.evaluateWeek(
            cycle: week.cycle, weekIndex: week.window.index, commitments: [commitment], settlement: nil,
            tasks: [GoalTaskSnapshot(id: task.id, isMissing: true)], now: week.window.endExclusive
        )
        #expect(!summary.hasRestrictedItems)
        #expect(summary.state == .pendingVerification(fulfilled: 0, total: 1, unknownCount: 1))
        #expect(summary.items.first?.verdict == .unknown)
    }

    @Test("同一主目标先合并秒数再换算分钟")
    func secondsAcrossTasks() throws {
        let week = try Week()
        let tasks = (0..<2).map { _ in GoalTaskSnapshot(id: UUID(), actualSecondsInWeek: 30) }
        let links = tasks.map { task in
            GoalTaskLink(
                cycleID: week.cycle.id, goalID: week.goal.id, taskID: task.id, reviewIdentity: task.reviewIdentity,
                origin: .local, linkedAt: week.window.start
            )
        }
        let point = try week.effort(tasks: tasks, links: links)
        #expect(point.totalActualMinutes == 1)
        #expect(point.goalActualMinutesByGoalID[week.goal.id] == 1)
    }

    @Test("周内更换主归属与解除关联按实际生效时间拆分投入")
    func changingPrimaryDuringWork() throws {
        let week = try Week()
        let start = week.window.start
        let change = start.addingTimeInterval(60)
        let unlink = change.addingTimeInterval(120)
        let task = GoalTaskSnapshot(
            id: UUID(), actualSecondsInWeek: 240,
            workSessions: [[DateInterval(start: start, duration: 240)]]
        )
        let other = UUID()
        let oldLink = GoalTaskLink(
            cycleID: week.cycle.id, goalID: week.goal.id, taskID: task.id, reviewIdentity: task.reviewIdentity,
            origin: .local, linkedAt: start, unlinkedAt: change
        )
        let newLink = GoalTaskLink(
            cycleID: week.cycle.id, goalID: other, taskID: task.id, reviewIdentity: task.reviewIdentity,
            origin: .local, linkedAt: change, unlinkedAt: unlink
        )
        let point = try week.effort(tasks: [task], links: [newLink, oldLink])
        #expect(point.totalActualMinutes == 4)
        #expect(point.goalActualMinutesByGoalID[week.goal.id] == 1)
        #expect(point.goalActualMinutesByGoalID[other] == 2)
    }

    @Test("提前结束的截止瞬间起不再计入阶段交付与系列次数")
    func exclusiveEarlyEnd() throws {
        let week = try Week()
        let cutoff = week.window.start.addingTimeInterval(3600)
        let stage = GoalTaskSnapshot(id: UUID())
        let series = UUID()
        let first = GoalTaskSnapshot(id: UUID(), repeatSeriesID: series)
        let repeated = try week.confirm(first, condition: .repeatCount(target: 2))
        var cycle = week.cycle
        cycle.status = .pendingReview
        cycle.endedEarlyAt = cutoff
        cycle.endReason = "提前收尾"
        for (time, expected) in [(cutoff.addingTimeInterval(-1), 1), (cutoff, 0)] {
            var delivery = try week.confirm(stage, condition: .stageDelivery(criteria: "阶段验收", requiresEvidence: true))
            delivery.stageDeliveries.append(GoalStageDeliveryEvidence(
                occurredAt: time, recordedAt: time, summary: "阶段通过"
            ))
            let tasks = [
                stage,
                GoalTaskSnapshot(id: first.id, isCompleted: true, completedAt: cutoff.addingTimeInterval(-60), repeatSeriesID: series),
                GoalTaskSnapshot(id: UUID(), isCompleted: true, completedAt: time, repeatSeriesID: series)
            ]
            let settled = try GoalSettlementEngine.createSettlement(
                cycle: cycle, weekIndex: week.window.index, commitments: [delivery, repeated],
                tasks: tasks, settledAt: cutoff
            )
            #expect(settled.effectiveEnd == cutoff)
            #expect(settled.totalCount == 2)
            #expect(settled.fulfilledCount == expected * 2)
            let progress = settled.records.first { $0.commitmentID == repeated.id }
            #expect(progress?.actualCount == 1 + expected)
        }
    }

    @Test("普通任务不能要求系列次数，周中新增不改变初始分母")
    func additionsAndRepeatEligibility() throws {
        let week = try Week()
        let first = GoalTaskSnapshot(id: UUID())
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try week.confirm(first, condition: .repeatCount(target: 3))
        }
        let original = try week.confirm(first)
        let next = GoalTaskSnapshot(id: UUID())
        let later = week.window.start.addingTimeInterval(3600)
        let added = try week.confirm(next, prior: [original], at: later)
        #expect(added.isExtraAddition)
        let summary = try GoalSettlementEngine.evaluateWeek(
            cycle: week.cycle, weekIndex: week.window.index, commitments: [original, added],
            settlement: nil, tasks: [first, next], now: later
        )
        #expect(summary.state == .provisional(fulfilled: 0, total: 1))
        #expect(summary.extraAdditionCommitments.first?.id == added.id)
    }

    @Test("先确认子项再选祖先，已确认项仍参与冲突核对")
    func previousChildExcludesNewParent() throws {
        let week = try Week()
        let parent = GoalTaskSnapshot(id: UUID())
        let middle = GoalTaskSnapshot(id: UUID(), parentTaskID: parent.id)
        let child = GoalTaskSnapshot(id: UUID(), parentTaskID: middle.id)
        let prior = try week.confirm(child)
        let draft = GoalCommitmentDraftItem(goalID: week.goal.id, taskID: parent.id, reviewIdentity: parent.reviewIdentity)
        let conflicts = GoalSettlementEngine.detectConflicts(
            drafts: [draft], existingCommitments: [prior],
            tasksByID: [child.id: child, middle.id: middle, parent.id: parent]
        )
        #expect(conflicts.contains { $0.kind == .parentChildOverlap && $0.involvedDraftIDs == [draft.id] })
    }

    @Test("外部任务切换到新一期，只按原执行实例识别已经完成的记录")
    func recurringOccurrenceHandoff() throws {
        let week = try Week()
        let original = GoalTaskSnapshot(id: UUID(), origin: .omniFocus, remoteID: "series")
        let draft = GoalCommitmentDraftItem(goalID: week.goal.id, taskID: original.id,
            reviewIdentity: original.reviewIdentity, origin: .omniFocus, remoteID: original.remoteID)
        let commitments = try GoalSettlementEngine.buildCommitments(
            cycle: week.cycle, weekIndex: 1, drafts: [draft], existingCommitments: [],
            goalsByID: [week.goal.id: week.goal], tasksByID: [original.id: original], confirmedAt: week.window.start
        )
        let next = GoalTaskSnapshot(id: original.id, reviewIdentity: UUID(), origin: .omniFocus,
            remoteID: original.remoteID)
        let history = GoalTaskSnapshot(id: UUID(), reviewIdentity: original.reviewIdentity, origin: .omniFocus,
            remoteID: "occurrence", isCompleted: true, completedAt: week.window.start.addingTimeInterval(60))
        let checked = try GoalSettlementEngine.evaluateWeek(
            cycle: week.cycle, weekIndex: 1, commitments: commitments, settlement: nil,
            tasks: [next, history], now: week.window.endExclusive
        )
        #expect(checked.state == .provisional(fulfilled: 1, total: 1))
        let unresolved = try GoalSettlementEngine.evaluateWeek(
            cycle: week.cycle, weekIndex: 1, commitments: commitments, settlement: nil,
            tasks: [next], now: week.window.endExclusive
        )
        #expect(unresolved.hasRestrictedItems)
        #expect(unresolved.items.isEmpty)
    }

    @Test("确认下周的承诺从周一起算，超过一周的未来草案不可直接确认")
    func preconfirmedNextWeekOnly() throws {
        let week = try Week()
        let task = GoalTaskSnapshot(id: UUID())
        let justBefore = week.window.start.addingTimeInterval(-1)
        let next = try week.confirm(task, at: justBefore)
        #expect(next.effectiveStart == week.window.start)
        let tooEarly = justBefore.addingTimeInterval(-week.window.endExclusive.timeIntervalSince(week.window.start))
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try week.confirm(task, at: tooEarly)
        }
    }
}
