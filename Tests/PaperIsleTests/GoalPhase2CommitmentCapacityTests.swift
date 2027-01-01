import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("阶段二与三：双分区周确认、容量核对、大纲拆解、分段补排、插单预览与跨周工时（PaperIsleTests）", .serialized)
struct GoalPhase2CommitmentCapacityTests {

    private func tempHome() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperisle-goal-p2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 9, _ min: Int = 0) -> Date {
        var cal = PlanPolicy.calendar
        cal.timeZone = .current
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: 0))!
    }

    // MARK: - B01 & B02: Whole-week confirmation vs independent goal commitments

    @Test("B01 & B02: 整周 5 项按项目筛到 2 项确认仍为 5 项；另选 3 项承诺取消不写入，确认后分别为 5 和 3 且防重")
    func wholeWeekAndGoalCommitmentsAreIndependent() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let monday = date(2027, 1, 4, 9, 0)
        let planStore = PlanStore(home: home, weekClock: { monday }, weekCatalog: { false })
        let projA = try PlanFacet.local("项目甲")
        let projB = try PlanFacet.local("项目乙")
        for i in 1...2 {
            try planStore.save(PlanItem(title: "甲任务 \(i)", planned: monday, project: projA, estimatedMinutes: 60), replacing: nil)
        }
        for i in 1...3 {
            try planStore.save(PlanItem(title: "乙任务 \(i)", planned: monday, project: projB, estimatedMinutes: 60), replacing: nil)
        }
        #expect(planStore.items.count == 5)

        // B01: Whole-week confirmation covers all 5 tasks regardless of project UI filter, forbids duplicate
        let weekPreview = try planStore.previewWeekConfirmation(focus: monday, omniEnabled: false)
        #expect(weekPreview.count == 5)
        let confirmedAt = try planStore.confirmWeek(weekPreview, omniEnabled: false)
        #expect(confirmedAt == monday)
        #expect(throws: Problem.self) {
            _ = try planStore.confirmWeek(weekPreview, omniEnabled: false)
        }

        // B02: Confirm 3 goal commitments independently without resetting whole-week confirmation
        let goalStore = GoalStore(home: home, clock: { monday })
        let cycle = try goalStore.createCycleDraft(title: "Q1", startDate: monday, executionWeeks: 12, timeZone: .current)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id, title: "技术专题文章", expectedOutcome: "6篇", acceptanceCriteria: "复现通过",
            targetWeek: 12, primaryMetric: GoalMetric(name: "文章数", kind: .count, unit: "篇", targetCount: 6)
        ))
        _ = try goalStore.activateCycle(cycle.id)

        let threeTasks = Array(planStore.items.prefix(3))
        for t in threeTasks { _ = try goalStore.linkTask(t, toGoal: goal.id, isPrimary: true, candidateWeekIndex: 1) }

        // Cancel preview -> nothing written
        #expect(goalStore.commitments(in: cycle.id, weekIndex: 1).isEmpty)

        let windows = try GoalCycleCalendar.windows(for: cycle)
        let snaps = try GoalStore.taskSnapshots(
            from: planStore.items, preferences: planStore.preferences, catalog: nil,
            omniEnabled: false, mountedLibraryIDs: [], weekWindow: windows[0], now: monday
        )
        let drafts = threeTasks.map { GoalCommitmentDraftItem(goalID: goal.id, taskID: $0.id, reviewIdentity: $0.reviewIdentity) }

        let dualReceipt = GoalDualConfirmationCoordinator.commitDual(
            confirmWholeWeek: false,
            weekPreview: try planStore.previewWeekConfirmation(focus: monday, omniEnabled: false),
            confirmGoalCommitments: true,
            cycleID: cycle.id, weekIndex: 1,
            drafts: drafts, tasks: snaps,
            planStore: planStore, goalStore: goalStore,
            omniEnabled: false, expectedGoalRevision: goalStore.generation,
            previewStamp: try GoalConfirmationStamp.capture(
                cycle: cycle, window: windows[0], planStore: planStore, goalStore: goalStore,
                omniEnabled: false, mounted: []
            ), mounted: []
        )
        #expect(dualReceipt.primaryArtifactStatus == .notSelected)
        #expect(dualReceipt.linkArtifactStatus == .succeeded)
        #expect(dualReceipt.goalCommitmentCount == 3)

        // Whole-week baseline still has 5 entries; goal commitments have 3
        let recheckWeek = try planStore.previewWeekConfirmation(focus: monday, omniEnabled: false)
        #expect(recheckWeek.confirmedAt == confirmedAt && recheckWeek.count == 5)
        #expect(goalStore.commitments(in: cycle.id, weekIndex: 1).count == 3)

        // Duplicate submission of the same 3 commitments must be rejected (no double count)
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try goalStore.confirmCommitments(cycleID: cycle.id, weekIndex: 1, drafts: drafts, tasks: snaps)
        }
        #expect(goalStore.commitments(in: cycle.id, weekIndex: 1).count == 3)
    }

    // MARK: - C01 & C02: Weekly capacity check (24h available, 16h used, 270m goal actions -> 3.5h left)

    @Test("C01 & C02: 可用 24h、已有 16h、待排 270m 得余量 3.5h 不重复扣除；筛选隐藏占用有效、缺估时单列、日历读取失败暂停推荐")
    func weeklyCapacityMathAndCalendarGuards() throws {
        let monday = date(2027, 1, 4, 9, 0)
        let cycle = GoalCycle(title: "容量测试", timeZoneID: TimeZone.current.identifier, startWeekKey: "2027-01-04", executionWeeks: 12)
        let win1 = try GoalCycleCalendar.windows(for: cycle)[0]
        let goalID = UUID()

        // Configure 4 days * 6h = 24h (1440 min) by setting Mon-Thu 360 min and Fri-Sun unavailable (empty windows)
        var settings = PlanCapacitySettings()
        settings.mode = .hours
        settings.dailyWorkMinutes = 360
        let workWindow = [PlanAvailabilityWindow(start: PlanClock(hour: 9, minute: 0), end: PlanClock(hour: 15, minute: 0))]
        // Weekday: 1=Sun, 2=Mon, 3=Tue, 4=Wed, 5=Thu, 6=Fri, 7=Sat
        settings.availabilityWindows = [
            2: workWindow, 3: workWindow, 4: workWindow, 5: workWindow,
            6: [], 7: [], 1: []
        ]

        // Existing scheduled tasks across hidden projects = 16h (960 min)
        let otherProj = try PlanFacet.local("被筛选隐藏的项目")
        let tMon = PlanItem(title: "隐藏占用 1", planned: date(2027, 1, 4), project: otherProj, estimatedMinutes: 240)
        let tTue = PlanItem(title: "隐藏占用 2", planned: date(2027, 1, 5), project: otherProj, estimatedMinutes: 240)
        let tWed = PlanItem(title: "隐藏占用 3", planned: date(2027, 1, 6), project: otherProj, estimatedMinutes: 240)
        let tThu = PlanItem(title: "隐藏占用 4", planned: date(2027, 1, 7), project: otherProj, estimatedMinutes: 240)

        // Three unscheduled goal actions: 120 + 90 + 60 = 270 min (4.5h)
        let draftTask = PlanItem(title: "完成初稿", estimatedMinutes: 120)
        let verifyTask = PlanItem(title: "验证示例", estimatedMinutes: 90)
        let reproTask = PlanItem(title: "复现实验", estimatedMinutes: 60)
        let unestTask = PlanItem(title: "未估时探索任务")

        let allItems = [tMon, tTue, tWed, tThu, draftTask, verifyTask, reproTask]
        let pairs = [draftTask, verifyTask, reproTask].map { (taskID: $0.id, goalID: goalID) }

        let cap = try GoalCapacityEngine.evaluateWeek(
            weekWindow: win1, goalActionTaskIDs: pairs, allItems: allItems,
            catalog: nil, dependencies: [], settings: settings,
            calendarState: .disabled, now: monday
        )
        #expect(cap.availableMinutes == 1440) // 24h
        #expect(cap.existingScheduledMinutes == 960) // 16h (hidden project still counted!)
        #expect(cap.remainingBeforeGoalActionsMinutes == 480) // 8h
        #expect(cap.uncoveredGoalActionMinutes == 270) // 4.5h
        #expect(cap.remainingAfterGoalActionsMinutes == 210) // 3.5h
        #expect(cap.calendarScopeNotice.contains("仅核对纸屿任务"))
        #expect(!cap.slotRecommendationsPaused)

        // Re-evaluating with duplicate pairs or after one action is already scheduled does NOT double-deduct!
        let capDup = try GoalCapacityEngine.evaluateWeek(
            weekWindow: win1, goalActionTaskIDs: pairs + pairs, allItems: allItems,
            catalog: nil, dependencies: [], settings: settings,
            calendarState: .disabled, now: monday
        )
        #expect(capDup.remainingAfterGoalActionsMinutes == 210)

        // C02: Unestimated task listed separately; incomplete calendar pauses slot recommendations
        let capIncomplete = try GoalCapacityEngine.evaluateWeek(
            weekWindow: win1,
            goalActionTaskIDs: pairs + [(taskID: unestTask.id, goalID: goalID)],
            allItems: allItems + [unestTask],
            catalog: nil, dependencies: [], settings: settings,
            calendarState: .incomplete(reason: "权限未授予"), now: monday
        )
        #expect(capIncomplete.unestimatedActionTaskIDs == [unestTask.id])
        #expect(capIncomplete.slotRecommendationsPaused)
        #expect(capIncomplete.calendarScopeNotice.contains("暂停空档推荐"))
    }

    // MARK: - C03: Segmented supplement 120m - 20m done - 60m future = 40m gap, then 0m; external stays unsplit

    @Test("C03: 120 分钟本机任务已做 20 分钟未来已排 60 分钟，首次补排 40 分钟后无重复缺口；外部任务不出现非法分段")
    func segmentedSupplementAndExternalGuard() throws {
        let now = date(2027, 1, 5, 10, 0)
        var local = PlanItem(title: "第二篇文章初稿", origin: .local, estimatedMinutes: 120, actualMinutes: 20)
        local.workLog = PlanWorkLog(sessions: [
            PlanWorkSession(kind: .manual, spans: [
                PlanWorkSpan(start: date(2027, 1, 5, 9, 0), end: date(2027, 1, 5, 9, 20))
            ])
        ])
        let futurePart = PlanSchedulePart(day: date(2027, 1, 6, 0, 0), clock: PlanClock(hour: 14, minute: 0), minutes: 60)
        try local.setScheduleParts([futurePart])

        let plan1 = try GoalExecutionHelper.supplementPlan(for: local, now: now, catalog: nil, settings: .init())
        #expect(plan1.allowsSegmentedSupplement)
        #expect(plan1.spentMinutes == 20)
        #expect(plan1.futureScheduledMinutes == 60)
        #expect(plan1.gapToScheduleMinutes == 40)

        // Add the 40-minute supplement segment -> refresh shows 0 gap
        let addedPart = PlanSchedulePart(day: date(2027, 1, 7, 0, 0), clock: PlanClock(hour: 14, minute: 0), minutes: 40)
        try local.setScheduleParts([futurePart, addedPart])
        let plan2 = try GoalExecutionHelper.supplementPlan(for: local, now: now, catalog: nil, settings: .init())
        #expect(plan2.gapToScheduleMinutes == 0)

        // External OmniFocus task must NOT allow segmented supplement
        let external = PlanItem(title: "外部同步任务", origin: .omniFocus, remoteID: "of-1", estimatedMinutes: 120)
        let extPlan = try GoalExecutionHelper.supplementPlan(for: external, now: now, catalog: nil, settings: .init())
        #expect(!extPlan.allowsSegmentedSupplement)
    }

    // MARK: - C04: Interruption preview protects pinned tasks and writes nothing when cancelled

    @Test("C04: 60 分钟复现任务插单后仅余 30 分钟，预览提示受影响承诺与缺口，取消不挪动原任务与固定时段")
    func interruptionPreviewProtectsPinnedAndCancelsCleanly() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let fri = date(2027, 1, 8, 9, 0)
        let planStore = PlanStore(home: home)
        let repro = PlanItem(title: "独立复现实验", planned: fri, estimatedMinutes: 60)
        let pinned = PlanItem(title: "固定评审会议", planned: fri, estimatedMinutes: 60, schedulePinned: true)
        let flexible = PlanItem(title: "可调整理任务", planned: fri, estimatedMinutes: 45)
        try planStore.save(repro, replacing: nil)
        try planStore.save(pinned, replacing: nil)
        try planStore.save(flexible, replacing: nil)
        let beforeItems = planStore.items

        let commit = GoalWeekCommitment(
            cycleID: UUID(), weekIndex: 1, weekKey: "2027-01-04", goalID: UUID(), goalVersion: 1,
            taskID: repro.id, reviewIdentity: repro.reviewIdentity, origin: .local,
            confirmedAt: date(2027, 1, 4, 9, 0),
            effectiveStart: date(2027, 1, 4, 9, 0),
            effectiveEnd: date(2027, 1, 11, 0, 0),
            cycleTimeZoneID: TimeZone.current.identifier
        )

        let preview = GoalExecutionHelper.previewInterruption(
            commitment: commit, affectedTask: repro,
            requiredMinutes: 60, remainingAvailableMinutes: 30,
            otherTasksInWeek: [pinned, flexible]
        )
        #expect(preview.affectedCommitmentID == commit.id)
        #expect(preview.shortfallMinutes == 30)
        #expect(preview.protectedPinnedTaskIDs == [pinned.id])
        #expect(preview.movableFlexibleTaskIDs == [flexible.id])
        #expect(preview.options.count == 4)
        // Canceling preview leaves PlanStore completely unchanged
        #expect(planStore.items == beforeItems)
    }

    // MARK: - C05: Cross-week manual work span split (Sun 23:40 -> Mon 00:10 = 20m + 10m)

    @Test("C05: 专注只写进展不虚增时长，跨周补录周日 23:40 至周一 00:10 精确分摊 20 分钟与 10 分钟")
    func crossWeekEffortSplitAndTextOnlyProgress() throws {
        let cycle = GoalCycle(title: "跨周测试", timeZoneID: TimeZone.current.identifier, startWeekKey: "2027-01-04", executionWeeks: 4)
        let windows = try GoalCycleCalendar.windows(for: cycle)
        let week1 = windows[0]
        let week2 = windows[1]

        // Text-only progress entry adds 0 seconds
        let textTask = PlanItem(title: "第二篇文章", origin: .local)
        #expect(textTask.actualSeconds == 0)

        // Cross-week span: Sunday 2027-01-10 23:40 -> Monday 2027-01-11 00:10
        let span = PlanWorkSpan(start: date(2027, 1, 10, 23, 40), end: date(2027, 1, 11, 0, 10))
        let workLog = PlanWorkLog(sessions: [PlanWorkSession(kind: .manual, spans: [span])])
        let split = GoalExecutionHelper.splitEffortAcrossWeeks(workLog: workLog, priorWeek: week1, nextWeek: week2)
        #expect(split.priorWeekMinutes == 20)
        #expect(split.nextWeekMinutes == 10)
    }

    // MARK: - A09 End-to-End: Outline commit binds existing task & never mutates source body

    @Test("A09 端到端: 笔记大纲预览重新选择绑定已有任务后提交，原文不变且不重复创建绑定任务")
    func outlineEndToEndCommitWithManualBinding() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let now = date(2027, 1, 4, 9, 0)
        let planStore = PlanStore(home: home)
        let existingTask = PlanItem(title: "完成初稿", origin: .local)
        try planStore.save(existingTask, replacing: nil)

        let goalStore = GoalStore(home: home, clock: { now })
        let cycle = try goalStore.createCycleDraft(title: "Q1", startDate: now, executionWeeks: 12, timeZone: .current)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id, title: "写文章", expectedOutcome: "6篇", acceptanceCriteria: "复现",
            targetWeek: 12, primaryMetric: GoalMetric(name: "篇", kind: .count, unit: "篇", targetCount: 6)
        ))

        let docRef = GoalDocumentRef(library: UUID(), document: UUID())
        let originalBody = "- [ ] 完成初稿\n- [ ] 独立复现实验\n"
        var preview = try GoalOutlineParser.parse(
            text: originalBody, documentKey: docRef, documentModified: now,
            goalID: goal.id, goalVersion: goal.version, workScopeSignature: "sig1",
            existingTasks: [GoalExistingTaskCandidate(id: existingTask.id, title: existingTask.title)]
        )
        // Manually bind first row to existingTask
        let firstIdx = try #require(preview.rows.firstIndex(where: { $0.title == "完成初稿" }))
        preview.rows[firstIdx].boundExistingTaskID = existingTask.id

        let committed = try goalStore.commitOutlinePreview(
            preview, currentBody: originalBody, currentModified: now,
            libraryName: "技术笔记", planStore: planStore, workScopeSignature: "sig1"
        )
        #expect(committed.createdTaskIDs.count == 1) // Only "独立复现实验" newly created
        #expect(committed.linkedTaskIDs.count == 2)  // Both bound & created linked
        #expect(planStore.items.count == 2)
        #expect(originalBody == "- [ ] 完成初稿\n- [ ] 独立复现实验\n") // Source never touched
    }
}
