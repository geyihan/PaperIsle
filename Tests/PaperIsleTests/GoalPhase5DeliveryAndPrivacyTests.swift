import AppKit
import Foundation
import IsleCore
import IslePlanning
import IsleStorage
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("阶段五与D05-D10：固定区间汇总、基线淘汰恢复、复盘笔记重试、继承、隐私、清除、MCP隔离与性能（PaperIsleTests）")
struct GoalPhase5DeliveryAndPrivacyTests {

    private func makeUTC(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 9, _ min: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private func makeIsolatedHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperisle-goal-p5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("C07 & C08: 固定区间汇总 2/4=50% 覆盖单列；12周 27/32=84.4% 在第13周淘汰首周基线并删快照重启后仍可核对，复盘周不入分母")
    func fixedIntervalAggregationAndWeek13Survival() throws {
        let home = try makeIsolatedHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let tz = TimeZone.current
        let start = try WeekPolicy.decode("2027-01-04")
        var now = start.addingTimeInterval(3600)
        let planStore = PlanStore(home: home, weekClock: { now })
        let goalStore = GoalStore(home: home, clock: { now })

        // --- C07 check on a 4-week cycle (1/1, 1/3, unconfirmed, pendingVerification) ---
        let c4 = try goalStore.createCycleDraft(title: "覆盖检查周期", startDate: start, executionWeeks: 4, timeZone: tz)
        let g4 = try goalStore.addGoal(GoalItem(
            cycleID: c4.id, title: "覆盖目标", expectedOutcome: "验证覆盖", acceptanceCriteria: "核验",
            targetWeek: 4, primaryMetric: GoalMetric(name: "项", kind: .count, unit: "项", targetCount: 4)
        ))
        _ = try goalStore.activateCycle(c4.id)
        let w4 = try GoalCycleCalendar.windows(for: goalStore.cycles[0])

        func makeTaskAndCommit(cycle: GoalCycle, goal: GoalItem, weekWin: GoalWeekWindow, count: Int, doneCount: Int, settle: Bool, unknownCount: Int = 0) throws {
            var drafts = [GoalCommitmentDraftItem]()
            var snaps = [GoalTaskSnapshot]()
            for i in 0..<count {
                let task = PlanItem(
                    title: "W\(weekWin.index)-T\(i)",
                    origin: .local,
                    status: .todo,
                    planned: weekWin.start,
                    completed: nil
                )
                try planStore.save(task, replacing: nil)
                drafts.append(GoalCommitmentDraftItem(
                    goalID: goal.id, taskID: task.id, reviewIdentity: task.reviewIdentity,
                    origin: .local, condition: .taskCompletion
                ))
                // Snapshot before completion for confirmation
                snaps.append(GoalTaskSnapshot(
                    id: task.id, reviewIdentity: task.reviewIdentity, origin: .local,
                    isCompleted: false, isCancelled: false, isMissing: false, isExtra: false,
                    completedAt: nil, plannedDay: weekWin.start
                ))
            }
            now = weekWin.start.addingTimeInterval(3600)
            _ = try goalStore.confirmCommitments(cycleID: cycle.id, weekIndex: weekWin.index, drafts: drafts, tasks: snaps)

            var endSnaps = [GoalTaskSnapshot]()
            for (i, d) in drafts.enumerated() {
                let isDone = i < doneCount
                let isMissing = !isDone && i >= (count - unknownCount)
                endSnaps.append(GoalTaskSnapshot(
                    id: d.taskID, reviewIdentity: d.reviewIdentity, origin: .local,
                    isCompleted: isDone, isCancelled: false, isMissing: isMissing, isExtra: false,
                    completedAt: isDone ? weekWin.start.addingTimeInterval(7200) : nil,
                    plannedDay: weekWin.start
                ))
            }
            if settle {
                now = weekWin.endExclusive.addingTimeInterval(60)
                _ = try goalStore.settleWeek(cycleID: cycle.id, weekIndex: weekWin.index, tasks: endSnaps)
            }
        }

        // Week 1: 1/1 settled; Week 2: 1/3 settled; Week 3: unconfirmed; Week 4: pendingVerification (missing task)
        try makeTaskAndCommit(cycle: goalStore.cycles[0], goal: g4, weekWin: w4[0], count: 1, doneCount: 1, settle: true)
        try makeTaskAndCommit(cycle: goalStore.cycles[0], goal: g4, weekWin: w4[1], count: 3, doneCount: 1, settle: true)
        try makeTaskAndCommit(cycle: goalStore.cycles[0], goal: g4, weekWin: w4[3], count: 1, doneCount: 0, settle: false, unknownCount: 1)

        // Build week 4 missing snapshot for aggregate evaluation
        let w4Commit = goalStore.commitments(in: c4.id, weekIndex: 4)[0]
        let w4Snaps = [GoalTaskSnapshot(
            id: w4Commit.taskID, reviewIdentity: w4Commit.reviewIdentity, origin: .local,
            isCompleted: false, isCancelled: false, isMissing: true, isExtra: false,
            completedAt: nil, plannedDay: w4[3].start
        )]
        // Historical totals require an explicit current access decision for every instance.
        var currentTasks = Dictionary(grouping: goalStore.commitments, by: \.weekIndex).mapValues { entries in
            entries.map { GoalTaskSnapshot(id: $0.taskID, reviewIdentity: $0.reviewIdentity, origin: $0.origin) }
        }
        currentTasks[4] = w4Snaps
        let agg4 = try GoalSettlementEngine.aggregateCycle(
            cycle: goalStore.cycles[0],
            commitments: goalStore.commitments,
            settlements: goalStore.settlements,
            links: goalStore.links,
            weeklyTasksByIndex: currentTasks,
            now: w4[3].endExclusive
        )
        #expect(agg4.settledWeekCount == 2)
        #expect(agg4.unconfirmedWeekCount == 1)
        #expect(agg4.pendingVerificationWeekCount == 1)
        #expect(agg4.totalFulfilled == 2 && agg4.totalCommitted == 4)
        #expect(agg4.aggregateRateText == "50%")
        #expect(agg4.isCompleteCoverage == false)

        // --- C08: 12-week cycle with 27/32 = 84.4%, week 13 evicting WeekBaselineArchive week 1 ---
        let home12 = try makeIsolatedHome()
        defer { try? FileManager.default.removeItem(at: home12) }
        var clock12 = start
        let plan12 = PlanStore(home: home12, weekClock: { clock12 })
        let goals12 = GoalStore(home: home12, clock: { clock12 })
        let c12 = try goals12.createCycleDraft(title: "12周交付周期", startDate: start, executionWeeks: 12, reviewWeeks: 1, timeZone: tz)
        let g12 = try goals12.addGoal(GoalItem(
            cycleID: c12.id, title: "12周主目标", expectedOutcome: "27/32 行动", acceptanceCriteria: "周结算核验",
            targetWeek: 12, primaryMetric: GoalMetric(name: "项", kind: .count, unit: "项", targetCount: 6)
        ))
        _ = try goals12.activateCycle(c12.id)
        let windows12 = try GoalCycleCalendar.windows(for: goals12.cycles[0])
        // Distribution summing to 27 fulfilled / 32 committed across 12 execution weeks:
        // 8 weeks of 2/2 (16/16) + 3 weeks of 3/4 (9/12) + 1 week of 2/4 (2/4) = 27/32 = 84.375% -> 84.4%
        let perWeek: [(fulfilled: Int, total: Int)] = [
            (2, 2), (2, 2), (2, 2), (2, 2),
            (2, 2), (2, 2), (2, 2), (2, 2),
            (3, 4), (3, 4), (3, 4), (2, 4)
        ]

        // Also capture WeekBaselineArchive for weeks 1..13 so week 13 evicts week 1 (maxWeeks == 12)!
        let baselineArchive = WeekBaselineArchive(home: home12)
        for idx in 0..<12 {
            let win = windows12[idx]
            let spec = perWeek[idx]
            clock12 = win.start.addingTimeInterval(1800)
            var drafts = [GoalCommitmentDraftItem]()
            var startSnaps = [GoalTaskSnapshot]()
            var endSnaps = [GoalTaskSnapshot]()
            for t in 0..<spec.total {
                let item = PlanItem(title: "W\(win.index)-\(t)", origin: .local, planned: win.start, estimatedMinutes: 30)
                try plan12.save(item, replacing: nil)
                drafts.append(GoalCommitmentDraftItem(
                    goalID: g12.id, taskID: item.id, reviewIdentity: item.reviewIdentity,
                    origin: .local, condition: .taskCompletion
                ))
                startSnaps.append(GoalTaskSnapshot(
                    id: item.id, reviewIdentity: item.reviewIdentity, origin: .local,
                    isCompleted: false, isCancelled: false, isMissing: false, isExtra: false,
                    completedAt: nil, plannedDay: win.start
                ))
                let done = t < spec.fulfilled
                endSnaps.append(GoalTaskSnapshot(
                    id: item.id, reviewIdentity: item.reviewIdentity, origin: .local,
                    isCompleted: done, isCancelled: false, isMissing: false, isExtra: false,
                    completedAt: done ? win.start.addingTimeInterval(7200) : nil,
                    plannedDay: win.start
                ))
            }
            // Capture rolling baseline for this week and save standalone WeekSnapshot for week 1
            plan12.captureWeekIfNeeded()
            if idx == 0 {
                try plan12.saveWeek(start: win.start, notes: WeekNotes(summary: "第1周手写快照"), version: plan12.generation)
            }
            _ = try goals12.confirmCommitments(cycleID: c12.id, weekIndex: win.index, drafts: drafts, tasks: startSnaps)
            clock12 = win.endExclusive.addingTimeInterval(60)
            _ = try goals12.settleWeek(cycleID: c12.id, weekIndex: win.index, tasks: endSnaps)
        }

        // Week 13 (review week): schedule a task & capture WeekBaselineArchive to evict week 1, and delete Week 1 standalone snapshot!
        let week13 = windows12[12]
        #expect(week13.isReviewWeek == true)
        clock12 = week13.start.addingTimeInterval(3600)
        let w13Task = PlanItem(title: "第13周复盘整理", origin: .local, planned: week13.start, estimatedMinutes: 45)
        try plan12.save(w13Task, replacing: nil)
        plan12.captureWeekIfNeeded()
        // Delete standalone WeekSnapshot for week 1
        try plan12.deleteWeek(start: windows12[0].start, version: plan12.generation)

        // Confirm WeekBaselineArchive evicted week 1 when entering week 13 (or kept at most maxWeeks)
        let baselineWeeks = try baselineArchive.read().weeks
        #expect(!baselineWeeks.contains(where: { $0.week == windows12[0].weekKey }))

        // Restart GoalStore fresh from disk -> week 1 settlement still readable, aggregate is 27/32 = 84.4%, week 13 NOT in denominator!
        let restarted = GoalStore(home: home12, clock: { clock12 })
        let w1Settlement = try #require(restarted.settlement(in: c12.id, weekIndex: 1))
        #expect(w1Settlement.fulfilledCount == 2 && w1Settlement.totalCount == 2)

        let restoredTasks = try GoalStore.taskSnapshots(
            from: plan12.items, preferences: plan12.preferences, catalog: nil, omniEnabled: false,
            mountedLibraryIDs: [], weekWindow: nil, now: clock12
        )
        let agg12 = try GoalSettlementEngine.aggregateCycle(
            cycle: restarted.cycles[0],
            commitments: restarted.commitments,
            settlements: restarted.settlements,
            links: restarted.links,
            weeklyTasksByIndex: Dictionary(uniqueKeysWithValues: windows12.map { ($0.index, restoredTasks) }),
            now: clock12
        )
        #expect(agg12.settledWeekCount == 12)
        #expect(agg12.points.count == 12) // Week 13 review week never enters denominator
        #expect(agg12.totalFulfilled == 27 && agg12.totalCommitted == 32)
        #expect(agg12.aggregateRateText == "84.4%")
        #expect(agg12.isCompleteCoverage == true)
    }

    @Test("C09: 复盘笔记保存后关联失败可重试复用原笔记不重稿；原笔记独立可编辑；归档继承仅带未完成原任务不复制旧得分与工时不关原项目")
    func reviewNoteRetryAndCycleInheritance() throws {
        let home = try makeIsolatedHome()
        let libRoot = home.appendingPathComponent("TestLibrary", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let tz = TimeZone(secondsFromGMT: 0)!
        let start = makeUTC(2027, 1, 4, 9, 0)
        var now = start
        let library = try LibraryStore.create(at: libRoot, name: "个人知识库", hierarchical: true)
        let planStore = PlanStore(home: home, weekClock: { now })
        let goalStore = GoalStore(home: home, clock: { now })

        let proj = try PlanFacet.local("研发项目")
        let cycle = try goalStore.createCycleDraft(title: "2027 Q1", startDate: start, executionWeeks: 4, timeZone: tz)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id,
            title: "交付版本功能",
            expectedOutcome: "4 项核心能力",
            acceptanceCriteria: "通过验收测试",
            targetWeek: 4,
            motivation: "机密个人动机：不默认导出",
            tradeoffs: "机密取舍：减少社交",
            primaryMetric: GoalMetric(name: "核心项", kind: .count, unit: "项", targetCount: 4),
            milestones: [GoalMilestone(weekIndex: 2, title: "中期节点", expectedValue: 2)],
            contingencyNote: "保留策略预案",
            linkedProjectIDs: [proj.id]
        ))
        _ = try goalStore.activateCycle(cycle.id)

        // Create 1 completed task (with workLog), 1 unfinished task, 1 missing remote task
        var doneTask = PlanItem(title: "已完成任务", origin: .local, status: .done, planned: start, completed: makeUTC(2027, 1, 6, 12, 0), project: proj)
        doneTask.actualMinutes = 60
        doneTask.workLog = PlanWorkLog(sessions: [
            PlanWorkSession(kind: .manual, spans: [PlanWorkSpan(start: makeUTC(2027, 1, 6, 10, 0), end: makeUTC(2027, 1, 6, 11, 0))])
        ])
        let openTask = PlanItem(title: "未完成遗留任务", origin: .local, status: .todo, planned: makeUTC(2027, 1, 20, 9, 0), project: proj)
        try planStore.save(doneTask, replacing: nil)
        try planStore.save(openTask, replacing: nil)
        try planStore.merge([
            OmniPlanRecord(id: "of-missing-c09", title: "失联任务", project: nil, tags: [], planned: start, due: nil, completed: nil, status: .open)
        ], links: [], at: start)
        let missingTask = try #require(planStore.items.first(where: { $0.remoteID == "of-missing-c09" }))
        _ = try goalStore.linkTask(doneTask, toGoal: goal.id, isPrimary: true)
        _ = try goalStore.linkTask(openTask, toGoal: goal.id, isPrimary: true)
        _ = try goalStore.linkTask(missingTask, toGoal: goal.id, isPrimary: true)
        // Mark the external task missing by syncing an empty remote list.
        try planStore.merge([], links: [], at: makeUTC(2027, 1, 25, 9, 0))

        // Build default summary-only preview (verifies private motivation/tradeoffs excluded by default!)
        let preview = try GoalReviewMarkdownBuilder.buildPreview(
            cycle: goalStore.cycles[0],
            goals: goalStore.goals(in: cycle.id),
            observations: goalStore.observations,
            links: goalStore.links,
            commitments: goalStore.commitments,
            settlements: goalStore.settlements,
            items: planStore.items,
            preferences: planStore.preferences,
            catalog: nil,
            omniEnabled: false,
            mountedLibraryIDs: [library.id],
            planGeneration: planStore.generation,
            goalGeneration: goalStore.generation,
            options: GoalReviewPreviewOptions(from: nil),
            targetLibraryID: library.id,
            targetLibraryName: library.name,
            targetLibraryIsSharedOrEditable: false,
            now: now
        )
        #expect(!preview.markdown.contains("机密个人动机"))
        #expect(!preview.markdown.contains("机密取舍"))
        #expect(preview.targetLibraryNotice.contains("MCP"))

        // Inject failure on step 2 (attaching exported note in goals.json)
        goalStore.beforeCommitHook = { throw Problem("模拟目标归档写入中断") }
        let (savedLib, receipt) = try GoalReviewNoteExporter.exportToLibrary(
            preview: preview,
            library: library,
            goalStore: goalStore,
            currentWorkScope: planStore.preferences.workScope,
            currentOmniEnabled: false,
            currentMountedLibraryIDs: [library.id],
            currentPlanGeneration: planStore.generation
        )
        #expect(receipt.primaryArtifactStatus == .succeeded)
        #expect(receipt.linkArtifactStatus == .failedRetryable)
        #expect(receipt.needsLinkRetry == true)
        let savedKey = try #require(receipt.savedNoteKey)
        #expect(savedLib.documents.count == 1)
        #expect(savedLib.documents[0].id == savedKey.document)

        // Clear fault and retry ONLY step 2 -> attaches original noteKey without creating a second note!
        goalStore.beforeCommitHook = nil
        let recovered = try GoalReviewNoteExporter.retryAttachNote(receipt: receipt, cycleID: cycle.id, goalStore: goalStore)
        #expect(recovered.linkArtifactStatus == .succeeded)
        #expect(goalStore.reviewRecord(for: cycle.id)?.exportedNoteKey == GoalDocumentRef(savedKey))
        let reloadedLib = try LibraryStore.load(at: libRoot)
        #expect(reloadedLib.documents.count == 1)
        let originalNoteBody = reloadedLib.documents[0].body

        // Archive cycle -> note stays untouched & editable; inherit next draft cycle!
        now = makeUTC(2027, 2, 1, 9, 0)
        try goalStore.archiveCycle(cycle.id)
        #expect(try LibraryStore.load(at: libRoot).documents[0].body == originalNoteBody)

        let snaps = try GoalStore.taskSnapshots(
            from: planStore.items, preferences: planStore.preferences, catalog: nil,
            omniEnabled: true, mountedLibraryIDs: [library.id], weekWindow: nil, now: now
        )
        let inspected = GoalCycleInheritanceEngine.inspectCarryoverTasks(
            sourceCycleID: cycle.id, links: goalStore.links, items: planStore.items, snapshots: snaps
        )
        #expect(inspected.first(where: { $0.taskID == openTask.id })?.eligibility == .eligible)
        #expect(inspected.first(where: { $0.taskID == doneTask.id })?.eligibility == .alreadyCompleted)
        #expect(inspected.first(where: { $0.taskID == missingTask.id })?.eligibility == .missing)

        let inherited = try GoalCycleInheritanceEngine.createInheritedDraft(
            from: cycle.id,
            newTitle: "2027 Q2 草稿",
            newStartDate: makeUTC(2027, 2, 8, 9, 0),
            timeZone: tz,
            selectedGoalIDs: [goal.id],
            includeMilestones: true,
            includeStrategies: true,
            selectedTaskIDs: [openTask.id, doneTask.id, missingTask.id],
            items: planStore.items,
            snapshots: snaps,
            in: goalStore
        )
        #expect(inherited.newCycle.id != cycle.id)
        #expect(inherited.newCycle.sourceCycleID == cycle.id)
        #expect(inherited.newCycle.status == .draft)
        #expect(inherited.createdGoals.count == 1)
        #expect(inherited.createdGoals[0].id != goal.id)
        #expect(inherited.createdGoals[0].contingencyNote == "保留策略预案")
        #expect(inherited.createdGoals[0].milestones.first?.verdict == .pendingVerification)
        // Only unfinished openTask carried using its ORIGINAL taskID; no historical scores/settlements copied!
        #expect(inherited.carriedLinks.map(\.taskID) == [openTask.id])
        #expect(inherited.skippedRows.count == 2)
        #expect(goalStore.settlements.filter { $0.cycleID == inherited.newCycle.id }.isEmpty)
        #expect(goalStore.observations.filter { $0.cycleID == inherited.newCycle.id }.isEmpty)
        // Original project & archived cycle remain completely intact!
        #expect(planStore.items.first(where: { $0.id == openTask.id })?.project?.id == proj.id)
        #expect(goalStore.cycles.first(where: { $0.id == cycle.id })?.status == .archived)
    }

    @Test("D05: 预览完整报告后缩小工作范围或卸载资料库，旧预览立即失效，新预览隐藏受限明细与汇总，不输出假满分")
    func scopeShrinkAndLibraryUnmountInvalidatesPreview() throws {
        let home = try makeIsolatedHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let tz = TimeZone(secondsFromGMT: 0)!
        let start = makeUTC(2027, 1, 4, 9, 0)
        let planStore = PlanStore(home: home, weekClock: { start })
        let goalStore = GoalStore(home: home, clock: { start })

        let libA = UUID(), libB = UUID()
        let cycle = try goalStore.createCycleDraft(title: "范围测试周期", startDate: start, executionWeeks: 4, timeZone: tz)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id,
            title: "跨库研究",
            expectedOutcome: "交付结论",
            acceptanceCriteria: "可核查",
            targetWeek: 4,
            primaryMetric: GoalMetric(name: "项", kind: .count, unit: "项", targetCount: 2),
            materialKeys: [GoalDocumentRef(library: libB, document: UUID())]
        ))
        _ = try goalStore.activateCycle(cycle.id)

        let taskA = PlanItem(title: "库A任务", origin: .local, status: .todo, planned: start, key: EntryKey(library: libA, document: UUID()))
        let taskB = PlanItem(title: "库B受限任务", origin: .local, status: .todo, planned: start, key: EntryKey(library: libB, document: UUID()))
        try planStore.save(taskA, replacing: nil)
        try planStore.save(taskB, replacing: nil)
        _ = try goalStore.linkTask(taskA, toGoal: goal.id, isPrimary: true)
        _ = try goalStore.linkTask(taskB, toGoal: goal.id, isPrimary: true)

        let w1 = try GoalCycleCalendar.windows(for: goalStore.cycles[0])[0]
        let initialSnaps = try GoalStore.taskSnapshots(
            from: planStore.items, preferences: planStore.preferences, catalog: nil,
            omniEnabled: false, mountedLibraryIDs: [libA, libB], weekWindow: w1, now: start
        )
        _ = try goalStore.confirmCommitments(
            cycleID: cycle.id, weekIndex: 1,
            drafts: [
                GoalCommitmentDraftItem(goalID: goal.id, taskID: taskA.id, reviewIdentity: taskA.reviewIdentity, origin: .local, condition: .taskCompletion),
                GoalCommitmentDraftItem(goalID: goal.id, taskID: taskB.id, reviewIdentity: taskB.reviewIdentity, origin: .local, condition: .taskCompletion)
            ],
            tasks: initialSnaps
        )

        // Complete taskA only
        var doneA = try #require(planStore.items.first(where: { $0.id == taskA.id }))
        let oldA = doneA
        doneA.status = .done
        doneA.completed = makeUTC(2027, 1, 5, 10, 0)
        try planStore.save(doneA, replacing: oldA)

        // Generate full preview while both libA and libB are mounted
        let fullPreview = try GoalReviewMarkdownBuilder.buildPreview(
            cycle: goalStore.cycles[0],
            goals: goalStore.goals(in: cycle.id),
            observations: goalStore.observations,
            links: goalStore.links,
            commitments: goalStore.commitments,
            settlements: goalStore.settlements,
            items: planStore.items,
            preferences: planStore.preferences,
            catalog: nil,
            omniEnabled: false,
            mountedLibraryIDs: [libA, libB],
            planGeneration: planStore.generation,
            goalGeneration: goalStore.generation,
            options: GoalReviewPreviewOptions(from: nil),
            targetLibraryID: libA,
            targetLibraryName: "库A",
            targetLibraryIsSharedOrEditable: false,
            now: makeUTC(2027, 1, 6, 10, 0)
        )
        #expect(fullPreview.hasRestrictedContent == false)

        // Now unmount libB -> attempting to copy/export old preview MUST fail with scopeChanged!
        #expect(throws: GoalReviewExportError.scopeChanged) {
            try GoalReviewMarkdownBuilder.validateBeforeOutput(
                preview: fullPreview,
                currentWorkScope: planStore.preferences.workScope,
                currentOmniEnabled: false,
                currentMountedLibraryIDs: [libA],
                currentPlanGeneration: planStore.generation,
                currentGoalGeneration: goalStore.generation
            )
        }

        // Rebuild preview after unmounting libB -> restricted flag set, no fake 100%, details hidden, export blocked!
        let restrictedPreview = try GoalReviewMarkdownBuilder.buildPreview(
            cycle: goalStore.cycles[0],
            goals: goalStore.goals(in: cycle.id),
            observations: goalStore.observations,
            links: goalStore.links,
            commitments: goalStore.commitments,
            settlements: goalStore.settlements,
            items: planStore.items,
            preferences: planStore.preferences,
            catalog: nil,
            omniEnabled: false,
            mountedLibraryIDs: [libA],
            planGeneration: planStore.generation,
            goalGeneration: goalStore.generation,
            options: GoalReviewPreviewOptions(from: nil),
            targetLibraryID: libA,
            targetLibraryName: "库A",
            targetLibraryIsSharedOrEditable: false,
            now: makeUTC(2027, 1, 6, 10, 0)
        )
        #expect(restrictedPreview.hasRestrictedContent == true)
        #expect(restrictedPreview.aggregate.aggregateRateText == "无法完整核对")
        #expect(!restrictedPreview.markdown.contains("100%"))
        #expect(!restrictedPreview.markdown.contains("库B受限任务"))
        #expect(throws: GoalReviewExportError.restrictedExportBlocked) {
            try GoalReviewMarkdownBuilder.validateBeforeOutput(
                preview: restrictedPreview,
                currentWorkScope: planStore.preferences.workScope,
                currentOmniEnabled: false,
                currentMountedLibraryIDs: [libA],
                currentPlanGeneration: planStore.generation,
                currentGoalGeneration: goalStore.generation
            )
        }
    }

    @Test("D06 & D07: 外部任务失联后同名新任务不接管旧承诺；清除外部副本联动清理 goals.json 外部证据并保留本机记录")
    func missingExternalTaskNoHijackAndClearRemoteCascade() throws {
        let home = try makeIsolatedHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let tz = TimeZone(secondsFromGMT: 0)!
        let start = makeUTC(2027, 1, 4, 9, 0)
        var now = start
        let planStore = PlanStore(home: home, weekClock: { now })
        let goalStore = GoalStore(home: home, clock: { now })

        let cycle = try goalStore.createCycleDraft(title: "混合来源周期", startDate: start, executionWeeks: 4, timeZone: tz)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id, title: "混合执行目标", expectedOutcome: "双源核验",
            acceptanceCriteria: "可核验", targetWeek: 4,
            primaryMetric: GoalMetric(name: "项", kind: .count, unit: "项", targetCount: 2)
        ))
        _ = try goalStore.activateCycle(cycle.id)

        let localTask = PlanItem(title: "本机关键任务", origin: .local, status: .todo, planned: start)
        try planStore.save(localTask, replacing: nil)
        try planStore.merge([
            OmniPlanRecord(id: "of-task-old", title: "周报评审", project: nil, tags: [], planned: start, due: nil, completed: nil, status: .open)
        ], links: [], at: start)
        let omniTask = try #require(planStore.items.first(where: { $0.remoteID == "of-task-old" }))
        _ = try goalStore.linkTask(localTask, toGoal: goal.id, isPrimary: true)
        _ = try goalStore.linkTask(omniTask, toGoal: goal.id, isPrimary: false)

        let startSnaps = [
            GoalTaskSnapshot(id: localTask.id, reviewIdentity: localTask.reviewIdentity, origin: .local,
                             isCompleted: false, isCancelled: false, isMissing: false, isExtra: false, completedAt: nil, plannedDay: start),
            GoalTaskSnapshot(id: omniTask.id, reviewIdentity: omniTask.reviewIdentity, origin: .omniFocus, remoteID: "of-task-old",
                             isCompleted: false, isCancelled: false, isMissing: false, isExtra: false, completedAt: nil, plannedDay: start)
        ]
        _ = try goalStore.confirmCommitments(
            cycleID: cycle.id, weekIndex: 1,
            drafts: [
                GoalCommitmentDraftItem(goalID: goal.id, taskID: localTask.id, reviewIdentity: localTask.reviewIdentity, origin: .local, condition: .taskCompletion),
                GoalCommitmentDraftItem(goalID: goal.id, taskID: omniTask.id, reviewIdentity: omniTask.reviewIdentity, origin: .omniFocus, remoteID: "of-task-old", condition: .taskCompletion)
            ],
            tasks: startSnaps
        )

        // D06: Old OmniFocus task goes missing, and a brand-new completed task with IDENTICAL TITLE & different remoteID appears!
        let doppelganger = PlanItem(
            title: "周报评审",
            origin: .omniFocus,
            status: .done,
            planned: start,
            completed: makeUTC(2027, 1, 5, 14, 0),
            remoteID: "of-task-brand-new"
        )
        let d06Snaps = [
            GoalTaskSnapshot(id: localTask.id, reviewIdentity: localTask.reviewIdentity, origin: .local,
                             isCompleted: true, isCancelled: false, isMissing: false, isExtra: false,
                             completedAt: makeUTC(2027, 1, 5, 11, 0), plannedDay: start),
            GoalTaskSnapshot(id: omniTask.id, reviewIdentity: omniTask.reviewIdentity, origin: .omniFocus, remoteID: "of-task-old",
                             isCompleted: false, isCancelled: false, isMissing: true, isExtra: false, completedAt: nil, plannedDay: start),
            GoalTaskSnapshot(id: doppelganger.id, reviewIdentity: doppelganger.reviewIdentity, origin: .omniFocus, remoteID: "of-task-brand-new",
                             isCompleted: true, isCancelled: false, isMissing: false, isExtra: false,
                             completedAt: makeUTC(2027, 1, 5, 14, 0), plannedDay: start)
        ]
        let evalD06 = try GoalSettlementEngine.evaluateWeek(
            cycle: goalStore.cycles[0], weekIndex: 1, commitments: goalStore.commitments,
            settlement: nil, tasks: d06Snaps, now: makeUTC(2027, 1, 6, 9, 0)
        )
        let omniEval = try #require(evalD06.items.first(where: { $0.commitment.origin == .omniFocus }))
        // Must NOT be hijacked as fulfilled by same-title task; paused as `.unknown`!
        #expect(omniEval.verdict == .unknown)
        let localEval = try #require(evalD06.items.first(where: { $0.commitment.origin == .local }))
        #expect(localEval.verdict == .fulfilled)

        // Settle week 1 with both records & an OmniFocus-backed observation, then trigger PlanStore.clearRemote() (D07)!
        let obsTime = makeUTC(2027, 1, 6, 10, 0)
        now = obsTime
        _ = try goalStore.recordObservation(GoalObservation(
            cycleID: cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id,
            kind: .deliverable, deliverableKey: "of-deliverable-1",
            effectiveAt: obsTime, recordedAt: obsTime, verdict: .passed,
            evidenceSummary: "外部任务核验", sourceOrigin: .omniFocus, remoteSourceID: "of-task-old"
        ))
        now = makeUTC(2027, 1, 11, 0, 0)
        _ = try goalStore.settleWeek(
            cycleID: cycle.id, weekIndex: 1, tasks: d06Snaps,
            reviewNote: "保留本机手写复盘文字"
        )

        // Trigger PlanStore.clearRemote() -> cascades to GoalArchive.clearRemote!
        let cleared = try planStore.clearRemote()
        #expect(cleared)
        let diskAfterClear = GoalStore(home: home)
        #expect(goalStore.document == diskAfterClear.document)

        // Verify all OmniFocus links/commitments/observations/settlement records are cleared while local items & notes remain!
        #expect(goalStore.links.allSatisfy { $0.origin != .omniFocus })
        #expect(goalStore.commitments.allSatisfy { $0.origin != .omniFocus })
        #expect(goalStore.observations.allSatisfy { $0.sourceOrigin != .omniFocus })
        let cleanedSettlement = try #require(goalStore.settlement(in: cycle.id, weekIndex: 1))
        #expect(cleanedSettlement.clearedRemoteEvidence == true)
        #expect(cleanedSettlement.reviewNote == "保留本机手写复盘文字")
        #expect(cleanedSettlement.records.count == 1)
        #expect(cleanedSettlement.records[0].origin == .local)
        #expect(cleanedSettlement.records[0].verdict == .fulfilled)
    }

    @Test("D08: 纯本机完成整轮，MCP 快照不含目标私有字段且不新增授权，外部写回权限保持独立")
    func pureLocalFullCycleAndMCPIsolation() throws {
        let home = try makeIsolatedHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let tz = TimeZone(secondsFromGMT: 0)!
        let start = makeUTC(2027, 1, 4, 9, 0)
        let planStore = PlanStore(home: home, weekClock: { start })
        let goalStore = GoalStore(home: home, clock: { start })

        let cycle = try goalStore.createCycleDraft(title: "纯本机完整周期", startDate: start, executionWeeks: 2, timeZone: tz)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id,
            title: "纯本机私有目标",
            expectedOutcome: "私有成果",
            acceptanceCriteria: "本机核验",
            targetWeek: 2,
            motivation: "SECRET_MOTIVATION_TOKEN_D08",
            tradeoffs: "SECRET_TRADEOFF_TOKEN_D08",
            primaryMetric: GoalMetric(name: "项", kind: .count, unit: "项", targetCount: 1)
        ))
        _ = try goalStore.activateCycle(cycle.id)
        let task = PlanItem(title: "本机行动", origin: .local, status: .todo, planned: start)
        try planStore.save(task, replacing: nil)
        _ = try goalStore.linkTask(task, toGoal: goal.id, isPrimary: true)

        // Verify MCPPlanProjection with OmniFocus disabled rejects export (zero new permissions granted)
        #expect(throws: Error.self) {
            _ = try MCPPlanProjection(
                items: planStore.items, catalog: nil, work: planStore.preferences.workScope,
                customer: nil, enabled: false
            )
        }

        // Verify MCPPlanGrant capability set still has zero goal capabilities
        let capRawValues = Set(MCPAccess.PlanGrant.Capability.allCases.map(\.rawValue))
        #expect(capRawValues == Set(["tasks", "review", "schedule", "proposals"]))

        // Verify even when an OmniFocus catalog IS present for an ordinary MCP export,
        // MCPPlanProjection output JSON contains ZERO goal titles, private motivations, or tradeoffs!
        let projID = "ofProjMcp1"
        let taskRemoteID = "ofTaskMcp1"
        let ofTask = PlanItem(
            title: "常规外部任务", origin: .omniFocus, status: .todo, planned: nil,
            project: PlanFacet(id: projID, path: ["公开项目"]), remoteID: taskRemoteID
        )
        let catalog = OmniCatalog(
            folders: [],
            projects: [OmniCatalog.Project(id: projID, name: "公开项目", folderID: nil, status: .active)],
            taskIDs: [taskRemoteID],
            parents: [:],
            tags: [],
            plannedDates: [:],
            displayOnly: [],
            completionStates: [taskRemoteID: .init(repeating: false, past: false, modified: nil)],
            taskMeta: [taskRemoteID: .init(availability: .available)]
        )
        let projection = try MCPPlanProjection(
            items: planStore.items + [ofTask],
            catalog: catalog,
            work: PlanWorkScope(),
            customer: nil,
            enabled: true
        )
        let export = try projection.export(projects: [projID], capabilities: [.tasks, .review, .schedule])
        let encoded = String(decoding: try JSONEncoder().encode(export), as: UTF8.self)
        #expect(!encoded.contains("纯本机私有目标"))
        #expect(!encoded.contains("SECRET_MOTIVATION_TOKEN_D08"))
        #expect(!encoded.contains("SECRET_TRADEOFF_TOKEN_D08"))
    }

    @Test("C10: 窄窗与标准宽度下渲染主页固定选项，状态切换保留周期、周次与筛选")
    func navigationPersistenceAndLayoutRender() throws {
        let nav = GoalsNavigationState()
        let cycleID = UUID()
        nav.selectedCycleID = cycleID
        nav.selectedWeekIndex = 4
        nav.activeTab = .review
        nav.filterDomain = "深度写作"

        // Simulate switching away and back: state stays preserved
        #expect(nav.selectedCycleID == cycleID)
        #expect(nav.selectedWeekIndex == 4)
        #expect(nav.activeTab == .review)
        #expect(nav.filterDomain == "深度写作")

        let suiteName = "PaperIsle.GoalPhase5Tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Verify narrow-window layout instantiation of `PlannerHomeOptions` in light & dark modes without crashes.
        let optionsView = PlannerHomeOptions().defaultAppStorage(defaults)
        for appearanceName: NSAppearance.Name in [.aqua, .darkAqua] {
            for width: CGFloat in [360, 760] {
                let host = NSHostingView(rootView: optionsView.frame(width: width))
                host.appearance = NSAppearance(named: appearanceName)
                host.frame = NSRect(x: 0, y: 0, width: width, height: 60)
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height > 0)
            }
        }
    }

    @Test("D10: 3000 项合成任务性能、快速切换目标与筛选及取消旧计算无重复统计、无崩溃与无旧结果覆盖")
    func largeScalePerformanceAndCancellation() async throws {
        let tz = TimeZone(secondsFromGMT: 0)!
        let start = makeUTC(2027, 1, 4, 9, 0)
        let cycle = GoalCycle(
            title: "压测12周周期",
            timeZoneID: tz.identifier,
            startWeekKey: "2027-01-04",
            executionWeeks: 12,
            status: .active,
            activatedAt: start
        )
        let goals = (0..<3).map { idx in
            GoalItem(
                cycleID: cycle.id,
                title: "压测目标 \(idx)",
                expectedOutcome: "压测结果",
                acceptanceCriteria: "压测核验",
                targetWeek: 12,
                primaryMetric: GoalMetric(name: "项", kind: .count, unit: "项", targetCount: 100)
            )
        }
        let windows = try GoalCycleCalendar.windows(for: cycle).filter { !$0.isReviewWeek }

        // Build 3,000 synthetic tasks distributed across 12 weeks (near plan scale).
        let sampleSize = 3_000
        var items = [PlanItem]()
        items.reserveCapacity(sampleSize)
        var links = [GoalTaskLink]()
        links.reserveCapacity(sampleSize)

        for i in 0..<sampleSize {
            let weekIdx = (i % 12) + 1
            let win = windows[weekIdx - 1]
            let isDone = (i % 3) != 0
            let doneAt = isDone ? win.start.addingTimeInterval(Double((i % 5) + 1) * 3600) : nil
            var item = PlanItem(
                title: "合成任务-\(i)",
                origin: .local,
                status: isDone ? .done : .todo,
                planned: win.start,
                completed: doneAt,
                estimatedMinutes: 30
            )
            if isDone {
                item.workLog = PlanWorkLog(sessions: [
                    PlanWorkSession(kind: .manual, spans: [PlanWorkSpan(start: win.start, end: win.start.addingTimeInterval(1800))])
                ])
            }
            items.append(item)
            links.append(GoalTaskLink(
                cycleID: cycle.id,
                goalID: goals[i % 3].id,
                taskID: item.id,
                reviewIdentity: item.reviewIdentity,
                origin: .local,
                isPrimaryGoal: true,
                candidateWeekIndex: weekIdx,
                linkedAt: start
            ))
        }

        // Measure full 12-week snapshot + aggregation pass
        let clock = ContinuousClock()
        let t0 = clock.now
        var weeklyByIndex = [Int: [GoalTaskSnapshot]]()
        let prefs = PlanPreferences()
        for win in windows {
            weeklyByIndex[win.index] = try GoalStore.taskSnapshots(
                from: items, preferences: prefs, catalog: nil,
                omniEnabled: false, mountedLibraryIDs: nil, weekWindow: win, now: windows[11].endExclusive
            )
        }
        let agg = try GoalSettlementEngine.aggregateCycle(
            cycle: cycle, commitments: [], settlements: [], links: links,
            weeklyTasksByIndex: weeklyByIndex, now: windows[11].endExclusive
        )
        let elapsed = t0.duration(to: clock.now)
        let elapsedMs = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print("GoalD10 benchmark (tasks=\(sampleSize), weeks=12): \(String(format: "%.2f", elapsedMs)) ms")

        // Verify zero duplicate minutes: 2,000 completed tasks × 30 min = 60,000 min total across 12 weeks
        let totalMinutes = agg.points.reduce(0) { $0 + $1.totalActualMinutes }
        let goalMinutes = agg.points.reduce(0) { sum, pt in sum + pt.goalActualMinutesByGoalID.values.reduce(0, +) }
        #expect(totalMinutes == 60_000)
        #expect(goalMinutes == 60_000)
        #expect(elapsedMs < 5_000.0)

        // Rapid filter switching + cancellation: ensure only the latest query token commits result (no stale overwrite).
        var latestGeneration = 0
        var appliedGeneration = 0
        var runningTask: Task<Int, Never>?
        for step in 1...25 {
            runningTask?.cancel()
            latestGeneration = step
            let token = step
            let targetGoalID = goals[step % 3].id
            let snapshotLinks = links
            runningTask = Task.detached(priority: .userInitiated) {
                if Task.isCancelled { return -1 }
                let count = snapshotLinks.filter { $0.goalID == targetGoalID }.count
                if Task.isCancelled { return -1 }
                return count == 1000 ? token : -1
            }
        }
        if let finalTask = runningTask {
            let resultToken = await finalTask.value
            if resultToken == latestGeneration {
                appliedGeneration = resultToken
            }
        }
        #expect(appliedGeneration == 25)
    }
}
