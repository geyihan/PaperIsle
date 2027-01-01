import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("阶段四：周复盘、结算不可变、目标调整、暂停终止与独立口径隔离（PaperIsleTests）")
struct GoalPhase4ReviewTests {

    private func makeUTC(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 9, _ min: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private func makeIsolatedHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperisle-goal-p4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("C06: 目标从 6 篇调整为 4 篇并验收 4 篇同时展示 66.7% 与 100%；暂停停推；终止不删任务；单位不兼容分段")
    func goalAdjustmentPauseAndTermination() throws {
        let home = try makeIsolatedHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let tz = TimeZone(secondsFromGMT: 0)!
        var now = makeUTC(2027, 1, 4, 9, 0)
        let planStore = PlanStore(home: home)
        let goalStore = GoalStore(home: home, clock: { now })

        let cycle = try goalStore.createCycleDraft(title: "12周写作周期", startDate: now, executionWeeks: 12, timeZone: tz)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id,
            title: "发表深度技术文章",
            expectedOutcome: "完成 6 篇可复现文章",
            acceptanceCriteria: "含实验复现脚本与笔记链接",
            targetWeek: 12,
            primaryMetric: GoalMetric(name: "已验收文章", kind: .count, unit: "篇", targetCount: 6, requiresEvidence: true)
        ))
        let task = PlanItem(title: "撰写第5篇文章", origin: .local, planned: makeUTC(2027, 1, 5, 9, 0), project: try .local("写作项目"))
        try planStore.save(task, replacing: nil)
        _ = try goalStore.linkTask(task, toGoal: goal.id, isPrimary: true, candidateWeekIndex: 2)
        _ = try goalStore.activateCycle(cycle.id)

        // Record 4 passed deliverables
        for idx in 1...4 {
            now = makeUTC(2027, 1, 4 + idx * 5, 10, 0)
            _ = try goalStore.recordObservation(GoalObservation(
                cycleID: cycle.id,
                goalID: goal.id,
                metricID: goal.primaryMetric.id,
                kind: .deliverable,
                deliverableKey: "article-\(idx)",
                effectiveAt: now,
                recordedAt: now,
                verdict: .passed,
                evidenceSummary: "文章 \(idx) 复现通过"
            ))
        }

        // Adjust target from 6 -> 4 at week 8
        now = makeUTC(2027, 2, 22, 10, 0)
        var adjustedMetric = goal.primaryMetric
        adjustedMetric.targetCount = 4
        let adjusted = try goalStore.adjustGoal(
            goalID: goal.id,
            newMetric: adjustedMetric,
            reason: "聚焦深度质量，调整为 4 篇精品"
        )
        #expect(adjusted.version == 2)
        #expect(adjusted.revisions.count == 1)
        #expect(adjusted.revisions[0].unitIncompatible == false)

        let eval = try GoalMetricEngine.evaluate(
            goal: adjusted, observations: goalStore.observations,
            cycle: goalStore.cycles[0], currentWeekIndex: 8, now: now
        )
        // Adjusted: 4/4 = 100%; Original: 4/6 = 66.7%
        #expect(eval.primary.primaryDisplay == "4/4")
        #expect(eval.primary.detailDisplay.contains("100%"))
        #expect(eval.originalPrimary?.primaryDisplay == "4/6")
        #expect(eval.originalPrimary?.detailDisplay.contains("66.7%") == true)

        // Pause goal -> stops appearing in weekly commitment recommendations!
        try goalStore.setGoalStatus(goalID: goal.id, status: .paused, reason: "阶段性暂停")
        let windows = try GoalCycleCalendar.windows(for: goalStore.cycles[0])
        let w2 = windows[1]
        let candidates = try GoalDualConfirmationCoordinator.candidates(
            cycle: goalStore.cycles[0],
            weekWindow: w2,
            goalStore: goalStore,
            planStore: planStore,
            omniEnabled: false,
            mountedLibraryIDs: nil
        )
        #expect(candidates.isEmpty)

        // Terminate goal with unlink option -> original PlanItem and project stay completely intact!
        try goalStore.setGoalStatus(goalID: goal.id, status: .terminated, reason: "转向新方向", unlinkTaskIDs: [task.id])
        #expect(planStore.items.contains(where: { $0.id == task.id && $0.status == .todo && $0.project?.name == "写作项目" }))
        #expect(goalStore.links(for: cycle.id, activeOnly: true).isEmpty)

        // Incompatible unit adjustment produces segmented readout rather than mixing units.
        let goal2 = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id,
            title: "性能与吞吐优化",
            expectedOutcome: "降低响应时间",
            acceptanceCriteria: "基准日志可复核",
            targetWeek: 12,
            primaryMetric: GoalMetric(name: "响应耗时", kind: .decrease, unit: "秒", startValue: 5, targetValue: 2)
        ))
        _ = try goalStore.recordObservation(GoalObservation(
            cycleID: cycle.id, goalID: goal2.id, metricID: goal2.primaryMetric.id,
            kind: .numeric, effectiveAt: now, recordedAt: now, value: 3.0, unit: "秒",
            verdict: .passed, evidenceSummary: "压测 3s"
        ))
        now = makeUTC(2027, 2, 24, 10, 0)
        let newMetric = GoalMetric(name: "吞吐量", kind: .increase, unit: "QPS", startValue: 100, targetValue: 300)
        let adjusted2 = try goalStore.adjustGoal(goalID: goal2.id, newMetric: newMetric, reason: "改为吞吐口径")
        #expect(adjusted2.revisions.last?.unitIncompatible == true)
        let eval2 = try GoalMetricEngine.evaluate(
            goal: adjusted2, observations: goalStore.observations,
            cycle: goalStore.cycles[0], currentWeekIndex: 8, now: now
        )
        #expect(!eval2.incompatibleSegments.isEmpty)
    }

    @Test("D09 & 第10-11节: 删除独立手写周快照与修改项目周分钟目标不篡改已结算周期；追加修订保留前后版本；生成有依据提示")
    func settlementIsolationRevisionAndPrompts() throws {
        let home = try makeIsolatedHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let tz = TimeZone.current
        let mon = try WeekPolicy.decode("2027-01-04")
        var now = mon.addingTimeInterval(3600)
        let planStore = PlanStore(home: home, weekClock: { now })
        let goalStore = GoalStore(home: home, clock: { now })

        let project = try PlanFacet.local("研究项目")
        var prefs = planStore.preferences
        prefs.weeklyProjectGoals = [project.id: 120]
        try planStore.configure(prefs)

        let cycle = try goalStore.createCycleDraft(title: "Q1 目标", startDate: mon, executionWeeks: 4, timeZone: tz)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id,
            title: "完成两篇论文草稿",
            expectedOutcome: "2 篇通过复核",
            acceptanceCriteria: "含独立复核记录",
            targetWeek: 4,
            primaryMetric: GoalMetric(name: "已验收", kind: .count, unit: "篇", targetCount: 2, requiresEvidence: true),
            milestones: [GoalMilestone(weekIndex: 1, title: "第1周里程碑", expectedValue: 1, expectedLabel: "1 篇")]
        ))
        _ = try goalStore.activateCycle(cycle.id)

        var task = PlanItem(title: "完成第1篇实验", origin: .local, planned: mon, project: project, estimatedMinutes: 60)
        try planStore.save(task, replacing: nil)
        _ = try goalStore.linkTask(task, toGoal: goal.id, isPrimary: true, candidateWeekIndex: 1)

        // Confirm week 1 commitment
        let w1 = try GoalCycleCalendar.windows(for: goalStore.cycles[0])[0]
        var snaps = try GoalStore.taskSnapshots(
            from: planStore.items, preferences: planStore.preferences, catalog: nil,
            omniEnabled: false, mountedLibraryIDs: nil, weekWindow: w1, now: now
        )
        let draft = GoalCommitmentDraftItem(
            goalID: goal.id, taskID: task.id, reviewIdentity: task.reviewIdentity,
            origin: .local, condition: .taskCompletion
        )
        let commits = try goalStore.confirmCommitments(cycleID: cycle.id, weekIndex: 1, drafts: [draft], tasks: snaps)

        // Complete task during week 1, record work log, save a standalone WeekSnapshot, and settle week 1.
        now = makeUTC(2027, 1, 7, 15, 0)
        let savedItem = try #require(planStore.items.first(where: { $0.id == task.id }))
        task = savedItem
        task.status = .done
        task.completed = now
        try planStore.save(task, replacing: savedItem)

        try planStore.saveWeek(start: mon, notes: WeekNotes(summary: "手写周复盘", improvements: "保持节奏"), version: planStore.generation)

        snaps = try GoalStore.taskSnapshots(
            from: planStore.items, preferences: planStore.preferences, catalog: nil,
            omniEnabled: false, mountedLibraryIDs: nil, weekWindow: w1, now: now
        )
        let liveSummary = try GoalSettlementEngine.evaluateWeek(
            cycle: goalStore.cycles[0], weekIndex: 1, commitments: goalStore.commitments,
            settlement: nil, tasks: snaps, now: now
        )
        let eval = try GoalMetricEngine.evaluate(
            goal: goal, observations: goalStore.observations,
            cycle: goalStore.cycles[0], currentWeekIndex: 1, now: now
        )
        // Evidence-based prompt: commitment fulfilled, milestone due this week, yet metric unmet -> actionsDoneMetricFlat; missing material -> insufficientEvidence
        let prompts = GoalSettlementEngine.reviewPrompts(
            goals: [goal],
            evaluations: [goal.id: eval],
            weekSummary: liveSummary,
            unscheduledCommitmentTaskCountByGoal: [:],
            goalActualMinutesByGoal: [goal.id: 60],
            missingMaterialCountByGoal: [goal.id: 1],
            currentWeekIndex: 1
        )
        #expect(prompts.contains(where: { $0.kind == .actionsDoneMetricFlat }))
        #expect(prompts.contains(where: { $0.kind == .insufficientEvidence }))

        now = makeUTC(2027, 1, 11, 9, 0)
        let settled = try goalStore.settleWeek(
            cycleID: cycle.id,
            weekIndex: 1,
            tasks: snaps,
            decisions: [GoalReviewDecision(goalID: goal.id, action: .continue, reason: "推进正常", recordedAt: now)],
            reviewNote: "第 1 周目标复盘"
        )
        #expect(settled.fulfilledCount == 1 && settled.totalCount == 1)

        // D09: Delete standalone WeekSnapshot AND change ProjectWeeklyGoals minutes from 120 -> 300!
        try planStore.deleteWeek(start: mon, version: planStore.generation)
        var changedPrefs = planStore.preferences
        changedPrefs.weeklyProjectGoals = [project.id: 300]
        try planStore.configure(changedPrefs)

        // Reopen GoalStore -> settled week 1 commitments & outcomes remain completely untouched!
        let reloadedGoals = GoalStore(home: home, clock: { now })
        let storedSettlement = try #require(reloadedGoals.settlement(in: cycle.id, weekIndex: 1))
        #expect(storedSettlement.fulfilledCount == 1 && storedSettlement.totalCount == 1)
        #expect(storedSettlement.reviewNote == "第 1 周目标复盘")

        // Auditable revision keeps both previous and new verdicts with reason & incremented version.
        let revised = try reloadedGoals.reviseWeekSettlement(
            cycleID: cycle.id,
            weekIndex: 1,
            commitmentID: commits[0].id,
            newVerdict: .missed,
            reason: "复核发现关键步骤缺失"
        )
        #expect(revised.version == 2)
        #expect(revised.fulfilledCount == 0)
        #expect(revised.revisions.count == 1)
        #expect(revised.revisions[0].previousVerdict == .fulfilled)
        #expect(revised.revisions[0].newVerdict == .missed)
        #expect(revised.revisions[0].reason == "复核发现关键步骤缺失")
    }
}
