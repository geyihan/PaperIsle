import Foundation
import IsleCore
import Testing
@testable import IslePlanning

@Suite("目标管理纯计算引擎（IslePlanning）")
struct GoalPlanningEngineTests {

    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!
    private let newYork = TimeZone(identifier: "America/New_York")!

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, _ s: Int = 0, in zone: TimeZone) -> Date {
        var cal = GoalCycleCalendar.calendar(in: zone)
        cal.timeZone = zone
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s))!
    }

    private func sampleCycle(
        title: String = "技术积累",
        startWeekKey: String = "2027-01-04",
        executionWeeks: Int = 12,
        status: GoalCycleStatus = .active,
        activatedAt: Date? = nil,
        zone: TimeZone? = nil
    ) -> GoalCycle {
        let tz = zone ?? shanghai
        let act = activatedAt ?? date(2027, 1, 4, 9, 0, 0, in: tz)
        return GoalCycle(
            title: title,
            theme: "深度写作",
            timeZoneID: tz.identifier,
            startWeekKey: startWeekKey,
            executionWeeks: executionWeeks,
            reviewWeeks: 1,
            status: status,
            activatedAt: act,
            createdAt: act,
            updatedAt: act
        )
    }

    private func sampleArticleGoal(cycleID: UUID, targetCount: Int = 6, requiresEvidence: Bool = true) -> GoalItem {
        GoalItem(
            cycleID: cycleID,
            title: "12 周内完成 6 篇可独立复现的技术文章",
            domain: "技术积累",
            expectedOutcome: "产出 6 篇含原理、操作、异常及复现记录的文章",
            acceptanceCriteria: "每篇必须通过独立复现并附带复现记录",
            targetWeek: 12,
            primaryMetric: GoalMetric(
                name: "已验收文章数",
                kind: .count,
                unit: "篇",
                required: true,
                targetCount: targetCount,
                requiresEvidence: requiresEvidence,
                checkWeeks: [4, 8, 12]
            ),
            milestones: [
                GoalMilestone(weekIndex: 4, title: "阶段验收一", expectedValue: 2, expectedLabel: "累计 2 篇"),
                GoalMilestone(weekIndex: 8, title: "阶段验收二", expectedValue: 4, expectedLabel: "累计 4 篇"),
                GoalMilestone(weekIndex: 12, title: "终期验收", expectedValue: 6, expectedLabel: "累计 6 篇")
            ]
        )
    }

    // MARK: - A02: 12-week boundaries (2027-01-04 -> 2027-03-28, review 2027-03-29..2027-04-04)

    @Test("A02: 2027-01-04 起始的 12 周周期边界与复盘周准确无漂移")
    func cycleBoundaries2027() throws {
        let cycle = sampleCycle()
        try cycle.validate()
        let bounds = try GoalCycleCalendar.executionBounds(for: cycle)
        #expect(GoalCycleCalendar.formatDayKey(bounds.start, in: shanghai) == "2027-01-04")
        #expect(GoalCycleCalendar.formatDayKey(bounds.lastDay, in: shanghai) == "2027-03-28")
        #expect(GoalCycleCalendar.formatDayKey(bounds.reviewStart, in: shanghai) == "2027-03-29")
        #expect(bounds.reviewLastDay.map { GoalCycleCalendar.formatDayKey($0, in: shanghai) } == "2027-04-04")

        let windows = try GoalCycleCalendar.windows(for: cycle)
        #expect(windows.count == 13)
        #expect(windows[0].index == 1 && windows[0].weekKey == "2027-01-04" && !windows[0].isReviewWeek)
        #expect(windows[11].index == 12 && windows[11].weekKey == "2027-03-22" && !windows[11].isReviewWeek)
        #expect(windows[12].index == 13 && windows[12].weekKey == "2027-03-29" && windows[12].isReviewWeek)
    }

    // MARK: - A03: Field-level validation & unknown enum rejection

    @Test("A03: 空标题、非法日期、零周、超限集合与未知枚举全部拦截并定位字段")
    func validationRejectsInvalidInputs() throws {
        var emptyTitle = sampleCycle(title: "   ")
        #expect(throws: GoalCyclePolicy.ValidationError.self) { try emptyTitle.validate() }
        do {
            try emptyTitle.validate()
        } catch let err as GoalCyclePolicy.ValidationError {
            #expect(err.field == "周期名称")
        }

        // Non-Monday date
        let tuesday = sampleCycle(startWeekKey: "2027-01-05")
        do {
            try tuesday.validate()
            Issue.record("Expected non-Monday rejection")
        } catch let err as GoalCyclePolicy.ValidationError {
            #expect(err.field == "开始周")
        }

        // Zero weeks
        let zeroWeeks = sampleCycle(executionWeeks: 0)
        do {
            try zeroWeeks.validate()
            Issue.record("Expected zero weeks rejection")
        } catch let err as GoalCyclePolicy.ValidationError {
            #expect(err.field == "执行周数")
        }

        // Oversized title (no silent truncation)
        emptyTitle = sampleCycle(title: String(repeating: "测", count: GoalCyclePolicy.maxTitle + 1))
        #expect(throws: GoalCyclePolicy.ValidationError.self) { try emptyTitle.validate() }

        // Oversized collection (> maxCycles)
        let tooManyCycles = (0...GoalCyclePolicy.maxCycles).map { i in
            sampleCycle(title: "草稿 \(i)", status: .draft)
        }
        let oversizedDoc = GoalArchiveDocument(cycles: tooManyCycles)
        #expect(throws: GoalCyclePolicy.ValidationError.self) { try oversizedDoc.validate() }

        // Unknown enum value in JSON must throw DecodingError
        let badJSON = Data(#"{"id":"00000000-0000-0000-0000-000000000001","name":"m","kind":"unknown_kind","unit":"","required":true,"requiresEvidence":false,"collectionMethod":"","checkWeeks":[]}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(GoalMetric.self, from: badJSON)
        }
    }

    // MARK: - A04: Overlapping cycle blocked for activation, allowed as draft; future non-overlapping allowed

    @Test("A04: 重叠周期可存草稿但拒绝启用，未来不重叠周期可设为待开始")
    func cycleOverlapRules() throws {
        let first = sampleCycle(title: "第一期", startWeekKey: "2027-01-04", status: .active)
        let g1 = sampleArticleGoal(cycleID: first.id)

        // Overlapping draft is allowed
        let overlapDraft = sampleCycle(title: "重叠草稿", startWeekKey: "2027-02-01", status: .draft)
        let docWithDraft = GoalArchiveDocument(cycles: [first, overlapDraft], goals: [g1])
        try docWithDraft.validate()

        // Promoting overlapping cycle to active/scheduled must fail
        var overlapActive = overlapDraft
        overlapActive.status = .scheduled
        let g2 = sampleArticleGoal(cycleID: overlapActive.id)
        let docOverlapFail = GoalArchiveDocument(cycles: [first, overlapActive], goals: [g1, g2])
        #expect(throws: Problem.self) { try docOverlapFail.validate() }

        // Future non-overlapping cycle (starts 2027-04-05) succeeds as scheduled
        let futureScheduled = sampleCycle(title: "第二期", startWeekKey: "2027-04-05", status: .scheduled)
        let g3 = sampleArticleGoal(cycleID: futureScheduled.id)
        let docValid = GoalArchiveDocument(cycles: [first, futureScheduled], goals: [g1, g3])
        try docValid.validate()
    }

    // MARK: - A05: Increase & Decrease metrics + boundary rejections

    @Test("A05: 数值提升 60%→80%@70% = 50%，数值降低 5s→2s@3s = 66.7%，非法配置被拦截")
    func numericIncreaseAndDecreaseMetrics() throws {
        let cycle = sampleCycle()
        let now = date(2027, 1, 20, 12, 0, 0, in: shanghai)

        let incMetric = GoalMetric(name: "测试覆盖率", kind: .increase, unit: "%", startValue: 60, targetValue: 80)
        try incMetric.validate(executionWeeks: 12)
        let incObs = GoalObservation(
            cycleID: cycle.id, goalID: UUID(), metricID: incMetric.id,
            kind: .numeric, effectiveAt: date(2027, 1, 15, 10, 0, 0, in: shanghai),
            recordedAt: date(2027, 1, 15, 10, 0, 0, in: shanghai),
            value: 70, unit: "%", verdict: .passed
        )
        let incEval = try GoalMetricEngine.evaluateMetric(incMetric, milestones: [], observations: [incObs], cycle: cycle, currentWeekIndex: 2, now: now)
        #expect(incEval.primaryDisplay == "50%")
        #expect(incEval.clampedBarFraction == 0.5)
        #expect(!incEval.status.isMet)

        let decMetric = GoalMetric(name: "冷启动耗时", kind: .decrease, unit: "秒", startValue: 5, targetValue: 2)
        try decMetric.validate(executionWeeks: 12)
        let decObs = GoalObservation(
            cycleID: cycle.id, goalID: UUID(), metricID: decMetric.id,
            kind: .numeric, effectiveAt: date(2027, 1, 16, 10, 0, 0, in: shanghai),
            recordedAt: date(2027, 1, 16, 10, 0, 0, in: shanghai),
            value: 3, unit: "秒", verdict: .passed
        )
        let decEval = try GoalMetricEngine.evaluateMetric(decMetric, milestones: [], observations: [decObs], cycle: cycle, currentWeekIndex: 2, now: now)
        #expect(decEval.primaryDisplay == "66.7%")
        #expect(!decEval.status.isMet)

        // Reversed, equal, non-finite inputs blocked
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            try GoalMetric(name: "反向提升", kind: .increase, unit: "%", startValue: 80, targetValue: 60).validate(executionWeeks: 12)
        }
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            try GoalMetric(name: "等值降低", kind: .decrease, unit: "秒", startValue: 3, targetValue: 3).validate(executionWeeks: 12)
        }
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            try GoalMetric(name: "非有限", kind: .increase, unit: "%", startValue: 0, targetValue: .infinity).validate(executionWeeks: 12)
        }
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            try GoalObservation(
                cycleID: cycle.id, goalID: UUID(), metricID: incMetric.id,
                kind: .numeric, effectiveAt: now, recordedAt: now,
                value: .nan, unit: "%", verdict: .passed
            ).validate(now: now, metric: incMetric)
        }
    }

    // MARK: - A06: Count metric deduplication & auditable revocation

    @Test("A06: 6 篇初稿 5 篇验收显示 5/6，重复提交不加分，撤回后 4/6 并保留原因与版本")
    func deliverableCountDeduplicationAndRevocation() throws {
        let cycle = sampleCycle()
        let goal = sampleArticleGoal(cycleID: cycle.id, targetCount: 6, requiresEvidence: true)
        let now = date(2027, 2, 10, 12, 0, 0, in: shanghai)
        var list = [GoalObservation]()

        // 5 passed with evidence + 1 draft lacking evidence (pending)
        for i in 1...5 {
            let obs = GoalObservation(
                cycleID: cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
                kind: .deliverable, deliverableKey: "article-\(i)",
                effectiveAt: date(2027, 1, 5 + i, 10, 0, 0, in: shanghai),
                recordedAt: date(2027, 1, 5 + i, 10, 5, 0, in: shanghai),
                unit: "篇", verdict: .passed, evidenceSummary: "复现日志 #\(i)"
            )
            let res = try GoalMetricEngine.prepareObservation(obs, for: goal, metric: goal.primaryMetric, cycle: cycle, existing: list, now: now)
            list = res.updatedList
            #expect(!res.deduplicated)
        }
        let draft6 = GoalObservation(
            cycleID: cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
            kind: .deliverable, deliverableKey: "article-6",
            effectiveAt: date(2027, 2, 1, 10, 0, 0, in: shanghai),
            recordedAt: date(2027, 2, 1, 10, 5, 0, in: shanghai),
            unit: "篇", verdict: .passed, evidenceSummary: "" // Missing evidence -> forced pendingVerification
        )
        let res6 = try GoalMetricEngine.prepareObservation(draft6, for: goal, metric: goal.primaryMetric, cycle: cycle, existing: list, now: now)
        list = res6.updatedList
        #expect(res6.saved.verdict == .pendingVerification)

        // Duplicate submission of article-1 does not add count
        let dup1 = GoalObservation(
            cycleID: cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
            kind: .deliverable, deliverableKey: "article-1",
            effectiveAt: date(2027, 1, 6, 10, 0, 0, in: shanghai),
            recordedAt: date(2027, 1, 6, 10, 5, 0, in: shanghai),
            unit: "篇", verdict: .passed, evidenceSummary: "复现日志 #1"
        )
        let dupRes = try GoalMetricEngine.prepareObservation(dup1, for: goal, metric: goal.primaryMetric, cycle: cycle, existing: list, now: now)
        #expect(dupRes.deduplicated)
        list = dupRes.updatedList

        var eval = try GoalMetricEngine.evaluate(goal: goal, observations: list, cycle: cycle, currentWeekIndex: 5, now: now)
        #expect(eval.primary.primaryDisplay == "5/6")
        #expect(eval.pendingDeliverableCount == 1)

        // Revoke article-5 with explicit reason
        let targetID = try #require(list.first(where: { $0.deliverableKey == "article-5" })?.id)
        let revoked = try GoalMetricEngine.correctObservation(
            id: targetID, in: list, newVerdict: .revoked,
            reason: "独立环境复现脚本报错，撤回验收", at: now, metric: goal.primaryMetric
        )
        list = revoked.updatedList
        #expect(revoked.saved.version == 2)
        #expect(revoked.saved.corrections.count == 1)
        #expect(revoked.saved.corrections[0].previousVerdict == .passed)
        #expect(revoked.saved.corrections[0].newVerdict == .revoked)
        #expect(revoked.saved.corrections[0].reason == "独立环境复现脚本报错，撤回验收")

        eval = try GoalMetricEngine.evaluate(goal: goal, observations: list, cycle: cycle, currentWeekIndex: 5, now: now)
        #expect(eval.primary.primaryDisplay == "4/6")
    }

    // MARK: - A07: Milestone 2/3, Manual missing evidence -> pendingVerification, Habit 2/3 unmet, unrecorded vs 0

    @Test("A07: 里程碑 2/3、人工验收缺依据待验证、持续行为本周 2/3 未达，缺测与实测 0 可区分")
    func milestoneManualHabitAndZeroDistinction() throws {
        let cycle = sampleCycle()
        let now = date(2027, 1, 10, 12, 0, 0, in: shanghai)

        // Milestone 2/3
        let msMetric = GoalMetric(name: "架构里程碑", kind: .milestone)
        let milestones = [
            GoalMilestone(weekIndex: 2, title: "原型通过", required: true, verdict: .passed, verifiedAt: now),
            GoalMilestone(weekIndex: 4, title: "压测达标", required: true, verdict: .passed, verifiedAt: now),
            GoalMilestone(weekIndex: 8, title: "上线验收", required: true, verdict: .pendingVerification)
        ]
        let msEval = try GoalMetricEngine.evaluateMetric(msMetric, milestones: milestones, observations: [], cycle: cycle, currentWeekIndex: 1, now: now)
        #expect(msEval.primaryDisplay == "2/3")
        #expect(!msEval.status.isMet)

        // Manual missing evidence -> pendingVerification, never percentage
        let manualMetric = GoalMetric(name: "代码质量人工审查", kind: .manual, requiresEvidence: true)
        let manualObs = GoalObservation(
            cycleID: cycle.id, goalID: UUID(), metricID: manualMetric.id,
            kind: .manualVerdict, effectiveAt: now, recordedAt: now,
            verdict: .passed, evidenceSummary: ""
        )
        let manualEval = try GoalMetricEngine.evaluateMetric(manualMetric, milestones: [], observations: [manualObs], cycle: cycle, currentWeekIndex: 1, now: now)
        #expect(manualEval.primaryDisplay == "待验证")
        #expect(manualEval.clampedBarFraction == nil)

        // Habit: unrecorded vs actual 0 vs 2/3
        let habitMetric = GoalMetric(name: "每周复盘练习", kind: .habit, unit: "次", weeklyTargetCount: 3)
        let unrecordedEval = try GoalMetricEngine.evaluateMetric(habitMetric, milestones: [], observations: [], cycle: cycle, currentWeekIndex: 1, now: now)
        #expect(unrecordedEval.status == .unrecorded)
        #expect(unrecordedEval.primaryDisplay == "未记录")

        let zeroObs = GoalObservation(
            cycleID: cycle.id, goalID: UUID(), metricID: habitMetric.id,
            kind: .habitCount, effectiveAt: date(2027, 1, 6, 10, 0, 0, in: shanghai),
            recordedAt: date(2027, 1, 6, 10, 0, 0, in: shanghai),
            count: 0, unit: "次", verdict: .passed
        )
        let zeroEval = try GoalMetricEngine.evaluateMetric(habitMetric, milestones: [], observations: [zeroObs], cycle: cycle, currentWeekIndex: 1, now: now)
        #expect(zeroEval.status != .unrecorded)
        #expect(zeroEval.primaryDisplay == "0/3次")
        #expect(zeroEval.detailDisplay.contains("本周未达"))

        let twoObs = GoalObservation(
            cycleID: cycle.id, goalID: UUID(), metricID: habitMetric.id,
            kind: .habitCount, effectiveAt: date(2027, 1, 8, 10, 0, 0, in: shanghai),
            recordedAt: date(2027, 1, 8, 10, 0, 0, in: shanghai),
            count: 2, unit: "次", verdict: .passed
        )
        let twoEval = try GoalMetricEngine.evaluateMetric(habitMetric, milestones: [], observations: [twoObs], cycle: cycle, currentWeekIndex: 1, now: now)
        #expect(twoEval.primaryDisplay == "2/3次")
        #expect(twoEval.detailDisplay.contains("本周未达"))
    }

    // MARK: - A09: Markdown Outline Batch Breakdown

    @Test("A09: 笔记大纲批量解析跳过代码/引文，已完成默认不选，原文变更后旧预览停止")
    func outlineParsingAndStaleCheck() throws {
        let docKey = GoalDocumentRef(library: UUID(), document: UUID())
        let mod1 = date(2027, 1, 10, 10, 0, 0, in: shanghai)
        let body = """
        # 第二篇文章
        > 引用说明不应成为任务
        ```swift
        // - [ ] 代码块里的假任务
        ```
        - [x] 已完成调研
        - [ ] 完成初稿
          - [ ] 绘制架构图
        - [ ] 独立复现实验
        """
        let existing = [GoalExistingTaskCandidate(id: UUID(), title: "完成初稿", projectName: "技术专题写作")]
        let preview = try GoalOutlineParser.parse(
            text: body, documentKey: docKey, documentModified: mod1,
            goalID: UUID(), goalVersion: 1, workScopeSignature: "all",
            existingTasks: existing
        )
        #expect(preview.rows.count == 5) // heading + 4 list items
        let doneRow = try #require(preview.rows.first(where: { $0.title == "已完成调研" }))
        #expect(doneRow.isCompletedInSource && !doneRow.selected)
        let draftRow = try #require(preview.rows.first(where: { $0.title == "完成初稿" }))
        #expect(draftRow.selected)
        #expect(draftRow.boundExistingTaskID == nil) // Never auto-merged by title!
        #expect(draftRow.similarCandidates.count == 1)

        // Source changed -> old preview stops before commit
        let modifiedBody = body + "\n- [ ] 新增步骤"
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            try GoalOutlineParser.validateBeforeCommit(
                preview: preview, currentBody: modifiedBody,
                currentModified: date(2027, 1, 10, 10, 5, 0, in: shanghai),
                currentGoalVersion: 1, currentWorkScopeSignature: "all"
            )
        }
    }

    // MARK: - B03..B10: Weekly commitments, conflicts, scoring, reopen, segments, repeats

    @Test("B03 & B04: 周中启用不倒填已完成项，无承诺周显示「—」，父子与同实例冲突拦截并可选择去重")
    func midWeekActivationAndConflictResolution() throws {
        let wed = date(2027, 1, 6, 10, 0, 0, in: shanghai)
        let cycle = sampleCycle(activatedAt: wed)
        let goal = sampleArticleGoal(cycleID: cycle.id)

        let doneTask = GoalTaskSnapshot(id: UUID(), isCompleted: true, completedAt: date(2027, 1, 5, 16, 0, 0, in: shanghai))
        let parent = GoalTaskSnapshot(id: UUID())
        let child1 = GoalTaskSnapshot(id: UUID(), parentTaskID: parent.id)
        let child2 = GoalTaskSnapshot(id: UUID(), parentTaskID: parent.id)
        let tasksByID = Dictionary(uniqueKeysWithValues: [doneTask, parent, child1, child2].map { ($0.id, $0) })

        // Done task cannot be backfilled
        let doneDraft = GoalCommitmentDraftItem(goalID: goal.id, taskID: doneTask.id, reviewIdentity: doneTask.reviewIdentity)
        let doneConflicts = GoalSettlementEngine.detectConflicts(drafts: [doneDraft], existingCommitments: [], tasksByID: tasksByID)
        #expect(doneConflicts.contains(where: { $0.kind == .alreadyCompletedBeforeConfirmation }))

        // Parent + 2 children + duplicate instance
        let drafts = [
            GoalCommitmentDraftItem(goalID: goal.id, taskID: parent.id, reviewIdentity: parent.reviewIdentity),
            GoalCommitmentDraftItem(goalID: goal.id, taskID: child1.id, reviewIdentity: child1.reviewIdentity),
            GoalCommitmentDraftItem(goalID: goal.id, taskID: child2.id, reviewIdentity: child2.reviewIdentity),
            GoalCommitmentDraftItem(goalID: goal.id, taskID: child1.id, reviewIdentity: child1.reviewIdentity)
        ]
        let conflicts = GoalSettlementEngine.detectConflicts(drafts: drafts, existingCommitments: [], tasksByID: tasksByID)
        #expect(conflicts.contains(where: { $0.kind == .duplicateExecutionInstance }))
        #expect(conflicts.contains(where: { $0.kind == .parentChildOverlap }))

        let keepChildren = GoalSettlementEngine.resolveConflicts(drafts: drafts, tasksByID: tasksByID, parentChildChoice: .keepChildrenOnly)
        #expect(keepChildren.count == 2)
        let keepParent = GoalSettlementEngine.resolveConflicts(drafts: drafts, tasksByID: tasksByID, parentChildChoice: .keepParentOnly)
        #expect(keepParent.count == 1)

        // Built commitment has real effectiveStart = Wednesday 10:00
        let built = try GoalSettlementEngine.buildCommitments(
            cycle: cycle, weekIndex: 1, drafts: keepChildren, existingCommitments: [],
            goalsByID: [goal.id: goal], tasksByID: tasksByID, confirmedAt: wed
        )
        #expect(built.allSatisfy { $0.effectiveStart == wed })

        // Week 2 has no commitments -> displays "—"
        let week2 = try GoalSettlementEngine.evaluateWeek(
            cycle: cycle, weekIndex: 2, commitments: built, settlement: nil,
            tasks: [doneTask, parent, child1, child2], now: date(2027, 1, 14, 10, 0, 0, in: shanghai)
        )
        #expect(week2.state == .uncommitted)
        #expect(week2.state.fractionText == "—")
    }

    @Test("B05/B06/B07/B08/B09/B10: 2/3 独立计分、下周一零点不入前周、重开撤回与结算不变、分段阶段交付与次数承诺")
    func commitmentScoringAndEdgeCases() throws {
        let mon = date(2027, 1, 4, 9, 0, 0, in: shanghai)
        let cycle = sampleCycle(activatedAt: mon)
        let goal = sampleArticleGoal(cycleID: cycle.id)

        let t1 = GoalTaskSnapshot(id: UUID())
        let t2 = GoalTaskSnapshot(id: UUID())
        let t3 = GoalTaskSnapshot(id: UUID())
        let tasksByID = Dictionary(uniqueKeysWithValues: [t1, t2, t3].map { ($0.id, $0) })

        let commits = try GoalSettlementEngine.buildCommitments(
            cycle: cycle, weekIndex: 1,
            drafts: [t1, t2, t3].map { GoalCommitmentDraftItem(goalID: goal.id, taskID: $0.id, reviewIdentity: $0.reviewIdentity) },
            existingCommitments: [], goalsByID: [goal.id: goal], tasksByID: tasksByID, confirmedAt: mon
        )

        // B05 + B06: t1 & t2 done in week 1, 8 extras done, t3 done at next Monday 00:00:00 (excluded from week 1)
        let nextMondayMidnight = date(2027, 1, 11, 0, 0, 0, in: shanghai)
        let t1Done = GoalTaskSnapshot(id: t1.id, isCompleted: true, completedAt: date(2027, 1, 6, 15, 0, 0, in: shanghai))
        let t2Done = GoalTaskSnapshot(id: t2.id, isCompleted: true, completedAt: date(2027, 1, 8, 17, 0, 0, in: shanghai))
        let t3Late = GoalTaskSnapshot(id: t3.id, isCompleted: true, completedAt: nextMondayMidnight)
        let extras = (1...8).map { i in
            GoalTaskSnapshot(id: UUID(), isCompleted: true, isExtra: true, completedAt: date(2027, 1, 5, 10 + i, 0, 0, in: shanghai))
        }

        let evalB05 = try GoalSettlementEngine.evaluateWeek(
            cycle: cycle, weekIndex: 1, commitments: commits, settlement: nil,
            tasks: [t1Done, t2Done, t3Late] + extras, now: date(2027, 1, 11, 9, 0, 0, in: shanghai)
        )
        #expect(evalB05.state == .provisional(fulfilled: 2, total: 3))
        #expect(evalB05.state.rateText == "66.7%")
        #expect(evalB05.extraCompletedTaskIDs.count == 8)

        // B07: Reopen during week 1 -> 1/3, complete again -> 2/3, settle -> reopen after settlement stays 2/3
        let t2Reopened = GoalTaskSnapshot(id: t2.id, isCompleted: false, completedAt: nil)
        let evalReopen = try GoalSettlementEngine.evaluateWeek(
            cycle: cycle, weekIndex: 1, commitments: commits, settlement: nil,
            tasks: [t1Done, t2Reopened, t3Late], now: date(2027, 1, 9, 10, 0, 0, in: shanghai)
        )
        #expect(evalReopen.state == .provisional(fulfilled: 1, total: 3))

        let settlement = try GoalSettlementEngine.createSettlement(
            cycle: cycle, weekIndex: 1, commitments: commits,
            tasks: [t1Done, t2Done, t3Late], settledAt: date(2027, 1, 11, 9, 0, 0, in: shanghai)
        )
        #expect(settlement.fulfilledCount == 2 && settlement.totalCount == 3)
        let afterSettleReopen = try GoalSettlementEngine.evaluateWeek(
            cycle: cycle, weekIndex: 1, commitments: commits, settlement: settlement,
            tasks: [t1Done, t2Reopened, t3Late], now: date(2027, 1, 12, 10, 0, 0, in: shanghai)
        )
        #expect(afterSettleReopen.state == .settled(fulfilled: 2, total: 3))
        #expect(afterSettleReopen.items.first(where: { $0.commitment.taskID == t2.id })?.subsequentStatusNote?.contains("重开") == true)

        // B08: Split task across 2 weeks with stageDelivery condition
        let splitTask = GoalTaskSnapshot(id: UUID(), hasScheduleParts: true, actualSecondsInWeek: 3600)
        var stageCommit = GoalWeekCommitment(
            cycleID: cycle.id, weekIndex: 2, weekKey: "2027-01-11", goalID: goal.id, goalVersion: 1,
            taskID: splitTask.id, reviewIdentity: splitTask.reviewIdentity, origin: .local,
            condition: .stageDelivery(criteria: "完成第一阶段提纲", requiresEvidence: true),
            confirmedAt: date(2027, 1, 11, 9, 0, 0, in: shanghai),
            effectiveStart: date(2027, 1, 11, 9, 0, 0, in: shanghai),
            effectiveEnd: date(2027, 1, 18, 0, 0, 0, in: shanghai),
            cycleTimeZoneID: shanghai.identifier
        )
        let stageBefore = try GoalSettlementEngine.evaluateWeek(
            cycle: cycle, weekIndex: 2, commitments: [stageCommit], settlement: nil,
            tasks: [splitTask], now: date(2027, 1, 15, 12, 0, 0, in: shanghai)
        )
        #expect(stageBefore.state == .provisional(fulfilled: 0, total: 1))
        stageCommit.stageDeliveries.append(GoalStageDeliveryEvidence(
            occurredAt: date(2027, 1, 15, 11, 0, 0, in: shanghai),
            recordedAt: date(2027, 1, 15, 11, 5, 0, in: shanghai),
            verdict: .passed, summary: "提纲已评审"
        ))
        let stageAfter = try GoalSettlementEngine.evaluateWeek(
            cycle: cycle, weekIndex: 2, commitments: [stageCommit], settlement: nil,
            tasks: [splitTask], now: date(2027, 1, 15, 12, 0, 0, in: shanghai)
        )
        #expect(stageAfter.state == .provisional(fulfilled: 1, total: 1))

        // B09 + B10: Repeat count condition (target 3): 2 done + 1 skipped -> 0; 3rd done -> 1; 4th done -> still 1 (actual 4/3)
        let seriesID = UUID()
        let repCommit = GoalWeekCommitment(
            cycleID: cycle.id, weekIndex: 3, weekKey: "2027-01-18", goalID: goal.id, goalVersion: 1,
            taskID: UUID(), reviewIdentity: UUID(), origin: .local, repeatSeriesID: seriesID,
            condition: .repeatCount(target: 3),
            confirmedAt: date(2027, 1, 18, 8, 0, 0, in: shanghai),
            effectiveStart: date(2027, 1, 18, 8, 0, 0, in: shanghai),
            effectiveEnd: date(2027, 1, 25, 0, 0, 0, in: shanghai),
            cycleTimeZoneID: shanghai.identifier
        )
        let o1 = GoalTaskSnapshot(id: UUID(), isCompleted: true, completedAt: date(2027, 1, 18, 12, 0, 0, in: shanghai), repeatSeriesID: seriesID)
        let o2 = GoalTaskSnapshot(id: UUID(), isCompleted: true, completedAt: date(2027, 1, 19, 12, 0, 0, in: shanghai), repeatSeriesID: seriesID)
        let oSkip = GoalTaskSnapshot(id: UUID(), isCompleted: true, completedAt: date(2027, 1, 20, 12, 0, 0, in: shanghai), repeatSeriesID: seriesID, repeatSkipped: true)
        let o3 = GoalTaskSnapshot(id: UUID(), isCompleted: true, completedAt: date(2027, 1, 21, 12, 0, 0, in: shanghai), repeatSeriesID: seriesID)
        let o4 = GoalTaskSnapshot(id: UUID(), isCompleted: true, completedAt: date(2027, 1, 22, 12, 0, 0, in: shanghai), repeatSeriesID: seriesID)

        let rep2 = try GoalSettlementEngine.evaluateWeek(cycle: cycle, weekIndex: 3, commitments: [repCommit], settlement: nil, tasks: [o1, o2, oSkip], now: date(2027, 1, 23, 0, 0, 0, in: shanghai))
        #expect(rep2.state == .provisional(fulfilled: 0, total: 1))
        #expect(rep2.items[0].actualCount == 2)

        let rep3 = try GoalSettlementEngine.evaluateWeek(cycle: cycle, weekIndex: 3, commitments: [repCommit], settlement: nil, tasks: [o1, o2, oSkip, o3], now: date(2027, 1, 23, 0, 0, 0, in: shanghai))
        #expect(rep3.state == .provisional(fulfilled: 1, total: 1))
        #expect(rep3.items[0].actualCount == 3)

        let rep4 = try GoalSettlementEngine.evaluateWeek(cycle: cycle, weekIndex: 3, commitments: [repCommit], settlement: nil, tasks: [o1, o2, oSkip, o3, o4], now: date(2027, 1, 23, 0, 0, 0, in: shanghai))
        #expect(rep4.state == .provisional(fulfilled: 1, total: 1))
        #expect(rep4.items[0].actualCount == 4)
    }

    // MARK: - C06, C07, C08, D02, D05

    @Test("C06: 目标从 6 篇改为 4 篇，验收 4 篇同时展示原始 66.7% 与调整后 100%")
    func adjustedTargetShowsOriginalAndAdjusted() throws {
        let cycle = sampleCycle()
        let now = date(2027, 3, 20, 12, 0, 0, in: shanghai)
        var goal = sampleArticleGoal(cycleID: cycle.id, targetCount: 6, requiresEvidence: false)
        var adjustedMetric = goal.primaryMetric
        adjustedMetric.targetCount = 4
        goal.revisions.append(GoalRevision(
            version: 2, changedAt: date(2027, 2, 1, 10, 0, 0, in: shanghai),
            reason: "聚焦深度质量，调整为 4 篇",
            previousMetric: goal.primaryMetric, newMetric: adjustedMetric,
            previousAcceptanceCriteria: goal.acceptanceCriteria, newAcceptanceCriteria: goal.acceptanceCriteria,
            observedSummaryAtChange: "1/6", unitIncompatible: false
        ))
        goal.primaryMetric = adjustedMetric
        goal.version = 2

        let obs = (1...4).map { i in
            GoalObservation(
                cycleID: cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
                kind: .deliverable, deliverableKey: "art-\(i)",
                effectiveAt: date(2027, 1, 10 + i * 5, 10, 0, 0, in: shanghai),
                recordedAt: date(2027, 1, 10 + i * 5, 10, 0, 0, in: shanghai),
                unit: "篇", verdict: .passed, evidenceSummary: "ok"
            )
        }
        let eval = try GoalMetricEngine.evaluate(goal: goal, observations: obs, cycle: cycle, currentWeekIndex: 11, now: now)
        #expect(eval.primary.primaryDisplay == "4/4")
        #expect(eval.primary.detailDisplay.contains("100%"))
        #expect(eval.originalPrimary?.primaryDisplay == "4/6")
        #expect(eval.originalPrimary?.detailDisplay.contains("66.7%") == true)
    }

    @Test("C07 & C08 & D05: 周期汇总使用分子之和/分母之和，不平均各周比例，复盘周不入分母，权限收缩隐藏假满分")
    func cycleAggregationCoverageAndScopeRestriction() throws {
        let cycle4 = sampleCycle(executionWeeks: 4)
        let windows4 = try GoalCycleCalendar.windows(for: cycle4)
        let goalID = UUID()

        func makeSettlement(cycle: GoalCycle, week: GoalWeekWindow, fulfilled: Int, total: Int) -> GoalWeekSettlement {
            let records = (0..<total).map { i in
                GoalCommitmentSettlementRecord(
                    commitmentID: UUID(), goalID: goalID, taskID: UUID(), reviewIdentity: UUID(),
                    origin: .local, verdict: i < fulfilled ? .fulfilled : .missed
                )
            }
            return GoalWeekSettlement(
                cycleID: cycle.id, weekIndex: week.index, weekKey: week.weekKey,
                settledAt: week.endExclusive, effectiveStart: week.start, effectiveEnd: week.endExclusive,
                records: records
            )
        }

        // C07: week 1 = 1/1, week 2 = 1/3, week 3 unconfirmed, week 4 pendingVerification (1 commitment unknown)
        let s1 = makeSettlement(cycle: cycle4, week: windows4[0], fulfilled: 1, total: 1)
        let s2 = makeSettlement(cycle: cycle4, week: windows4[1], fulfilled: 1, total: 3)
        let w4Commit = GoalWeekCommitment(
            cycleID: cycle4.id, weekIndex: 4, weekKey: windows4[3].weekKey, goalID: goalID, goalVersion: 1,
            taskID: UUID(), reviewIdentity: UUID(), origin: .local,
            confirmedAt: windows4[3].start, effectiveStart: windows4[3].start, effectiveEnd: windows4[3].endExclusive,
            cycleTimeZoneID: shanghai.identifier
        )
        func snapshots(_ week: GoalWeekSettlement) -> [GoalTaskSnapshot] {
            week.records.map { GoalTaskSnapshot(id: $0.taskID, reviewIdentity: $0.reviewIdentity, origin: $0.origin) }
        }
        let unknown = GoalTaskSnapshot(id: w4Commit.taskID, reviewIdentity: w4Commit.reviewIdentity, isMissing: true)
        let agg4 = try GoalSettlementEngine.aggregateCycle(
            cycle: cycle4, commitments: [w4Commit], settlements: [s1, s2], links: [],
            weeklyTasksByIndex: [1: snapshots(s1), 2: snapshots(s2), 4: [unknown]], now: date(2027, 2, 1, 12, 0, 0, in: shanghai)
        )
        #expect(agg4.settledWeekCount == 2)
        #expect(agg4.unconfirmedWeekCount == 1)
        #expect(agg4.pendingVerificationWeekCount == 1)
        #expect(agg4.totalFulfilled == 2 && agg4.totalCommitted == 4)
        #expect(agg4.aggregateRateText == "50%")
        #expect(!agg4.isCompleteCoverage)

        // C08: 12 weeks totaling 27/32 = 84.4%
        let cycle12 = sampleCycle(executionWeeks: 12)
        let windows12 = try GoalCycleCalendar.windows(for: cycle12)
        // Distribute 27/32 across 12 weeks: 8 weeks of 2/2 (16/16), 3 weeks of 3/4 (9/12), 1 week of 2/4 (2/4) -> 27/32
        var settlements12 = [GoalWeekSettlement]()
        for i in 0..<12 {
            let (f, t) = i < 8 ? (2, 2) : (i < 11 ? (3, 4) : (2, 4))
            settlements12.append(makeSettlement(cycle: cycle12, week: windows12[i], fulfilled: f, total: t))
        }
        let agg12 = try GoalSettlementEngine.aggregateCycle(
            cycle: cycle12, commitments: [], settlements: settlements12, links: [],
            weeklyTasksByIndex: Dictionary(uniqueKeysWithValues: settlements12.map { ($0.weekIndex, snapshots($0)) }),
            now: date(2027, 4, 2, 12, 0, 0, in: shanghai)
        )
        #expect(agg12.points.count == 12) // Week 13 excluded!
        #expect(agg12.totalFulfilled == 27 && agg12.totalCommitted == 32)
        #expect(agg12.aggregateRateText == "84.4%")
        #expect(agg12.isCompleteCoverage)

        // D05: If a task in s1 becomes restricted, aggregate must suppress fake 100% score
        let restrictedTaskID = s1.records[0].taskID
        let restrictedSnap = GoalTaskSnapshot(
            id: restrictedTaskID, reviewIdentity: s1.records[0].reviewIdentity,
            isVisibleInCurrentScope: false, isRestrictedByScope: true
        )
        let restrictedAgg = try GoalSettlementEngine.aggregateCycle(
            cycle: cycle4, commitments: [], settlements: [s1], links: [],
            weeklyTasksByIndex: [1: [restrictedSnap]], now: date(2027, 2, 1, 12, 0, 0, in: shanghai)
        )
        #expect(restrictedAgg.hasRestrictedSuppression)
        #expect(restrictedAgg.aggregateRatio == nil)
        #expect(restrictedAgg.aggregateRateText == "无法完整核对")
    }

    @Test("D02: 时区切换不漂移历史周、检测周界差异、DST 缺失时刻拒绝排期")
    func timeZoneAndDSTGuards() throws {
        // US Eastern DST spring forward on 2027-03-14 02:30 does not exist!
        #expect(!GoalCycleCalendar.isSchedulableLocalTime(year: 2027, month: 3, day: 14, hour: 2, minute: 30, in: newYork))
        #expect(GoalCycleCalendar.isSchedulableLocalTime(year: 2027, month: 3, day: 14, hour: 3, minute: 30, in: newYork))

        // Cross-year cycle starting 2026-12-28 for 12 weeks in America/New_York spans DST smoothly
        let crossYear = sampleCycle(startWeekKey: "2026-12-28", executionWeeks: 12, zone: newYork)
        let windows = try GoalCycleCalendar.windows(for: crossYear)
        #expect(windows.count == 13)
        #expect(windows[0].weekKey == "2026-12-28")
        #expect(windows[1].weekKey == "2027-01-04")
        #expect(windows[11].weekKey == "2027-03-15") // Monday right after DST spring-forward!

        // Switching device zone to Asia/Shanghai at instant near week boundary detects zone mismatch
        let sundayNightNY = date(2027, 1, 10, 22, 0, 0, in: newYork) // Monday morning in Shanghai!
        let cmp = try GoalCycleCalendar.compareZones(cycle: crossYear, at: sundayNightNY, currentZone: shanghai)
        #expect(cmp.differs)
        #expect(!cmp.uniqueMatch)
        #expect(cmp.cycleDateLabel == "2027-01-10")
        #expect(cmp.currentDateLabel == "2027-01-11")
    }
}
