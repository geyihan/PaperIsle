import Darwin
import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("阶段一：目标档案、重启恢复、并发与失败路径（PaperIsleTests）", .serialized)
struct GoalPhase1ArchiveTests {

    private func tempHome() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperisle-goal-p1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 9, _ min: Int = 0) -> Date {
        var cal = GoalCycleCalendar.calendar(in: shanghai)
        cal.timeZone = shanghai
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: 0))!
    }

    // MARK: - A01: Legacy plan untouched when goals unused

    @Test("A01: 旧计划未启用目标时打开与退出不创建 goals.json，不升级或写入 plans.json")
    func legacyPlanUntouchedWithoutGoals() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let planStore = PlanStore(home: home)
        let task = PlanItem(title: "旧计划原有任务", planned: date(2027, 1, 5))
        try planStore.save(task, replacing: nil)
        let planFile = home.appendingPathComponent(PlanArchivePolicy.file)
        let beforeBytes = try Data(contentsOf: planFile)

        // Open GoalStore read-only (simulating viewing planner without enabling goals)
        let goalStore = GoalStore(home: home)
        #expect(!goalStore.hasPersistedArchive)
        #expect(goalStore.cycles.isEmpty)
        #expect(goalStore.issue == nil)

        let goalFile = home.appendingPathComponent(GoalArchivePolicy.file)
        #expect(!FileManager.default.fileExists(atPath: goalFile.path))

        // Plan archive bytes remain bit-for-bit identical
        let reloadedPlans = PlanStore(home: home)
        #expect(reloadedPlans.items.count == 1)
        let afterBytes = try Data(contentsOf: planFile)
        #expect(beforeBytes == afterBytes)
    }

    // MARK: - A02: Create 2027-01-04 12-week cycle, add goal, restart & reload

    @Test("A02: 创建 2027-01-04 起始的 12 周周期并重启重新加载，日期与目标完全一致")
    func create12WeekCycleAndPersistAcrossRestart() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let start = date(2027, 1, 4, 9, 0)
        let store1 = GoalStore(home: home, clock: { start })
        let cycle = try store1.createCycleDraft(
            title: "技术积累", theme: "深度文章", startDate: start,
            executionWeeks: 12, reviewWeeks: 1, timeZone: shanghai
        )
        let goal = GoalItem(
            cycleID: cycle.id, title: "12 周完成 6 篇可复现文章", domain: "技术",
            expectedOutcome: "6 篇完整文章与复现记录", acceptanceCriteria: "独立环境复现通过",
            targetWeek: 12,
            primaryMetric: GoalMetric(name: "已验收文章", kind: .count, unit: "篇", targetCount: 6, requiresEvidence: true)
        )
        let savedGoal = try store1.addGoal(goal)
        let activated = try store1.activateCycle(cycle.id)
        #expect(activated.status == .active)

        // Simulate app restart with a brand new GoalStore instance
        let store2 = GoalStore(home: home, clock: { start })
        #expect(store2.hasPersistedArchive)
        #expect(store2.issue == nil)
        let restoredCycle = try #require(store2.cycles.first(where: { $0.id == cycle.id }))
        let bounds = try GoalCycleCalendar.executionBounds(for: restoredCycle)
        #expect(GoalCycleCalendar.formatDayKey(bounds.start, in: shanghai) == "2027-01-04")
        #expect(GoalCycleCalendar.formatDayKey(bounds.lastDay, in: shanghai) == "2027-03-28")
        #expect(GoalCycleCalendar.formatDayKey(bounds.reviewStart, in: shanghai) == "2027-03-29")
        #expect(store2.goals(in: cycle.id).first?.id == savedGoal.id)
    }

    // MARK: - A03 & A04: Draft preserved on validation failure; overlap activation rejected

    @Test("A03 & A04: 先存草稿再提交非法输入保留原草稿；重叠第二周期可存草稿但拒绝启用，未来不重叠可待开始")
    func draftProtectionAndOverlapRulesOnDisk() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let now = date(2027, 1, 4, 10, 0)
        let store = GoalStore(home: home, clock: { now })
        let draft = try store.createCycleDraft(title: "首轮草稿", startDate: now, executionWeeks: 12, timeZone: shanghai)

        // Invalid submissions must fail without corrupting saved draft
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try store.createCycleDraft(title: "  ", startDate: now, executionWeeks: 12, timeZone: shanghai)
        }
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            _ = try store.createCycleDraft(title: "零周", startDate: now, executionWeeks: 0, timeZone: shanghai)
        }
        #expect(store.cycles.count == 1 && store.cycles[0].id == draft.id)

        // Activate first cycle
        _ = try store.addGoal(GoalItem(
            cycleID: draft.id, title: "核心目标", expectedOutcome: "结果", acceptanceCriteria: "验收",
            targetWeek: 12, primaryMetric: GoalMetric(name: "数量", kind: .count, unit: "项", targetCount: 3)
        ))
        _ = try store.activateCycle(draft.id)

        // Create overlapping second cycle as draft -> allowed; activate -> rejected
        let overlap = try store.createCycleDraft(title: "重叠周期", startDate: date(2027, 2, 1), executionWeeks: 12, timeZone: shanghai)
        _ = try store.addGoal(GoalItem(
            cycleID: overlap.id, title: "重叠目标", expectedOutcome: "结果", acceptanceCriteria: "验收",
            targetWeek: 12, primaryMetric: GoalMetric(name: "数量", kind: .count, unit: "项", targetCount: 2)
        ))
        #expect(throws: Problem.self) {
            _ = try store.activateCycle(overlap.id)
        }

        // Shift second cycle to non-overlapping future start (2027-04-05) -> becomes scheduled
        var future = overlap
        future.startWeekKey = "2027-04-05"
        try store.updateCycle(future)
        let scheduled = try store.activateCycle(future.id)
        #expect(scheduled.status == .scheduled)
        #expect(store.cycles.first(where: { $0.id == draft.id })?.status == .active)
    }

    // MARK: - A08: Same project linked to two goals, task linked to both -> single primary effort attribution

    @Test("A08: 同项目关联两目标、任务 A 同时关联两目标且投入 50 分钟，主目标归集 50 分钟，周期仍为 50 分钟")
    func multiGoalEffortAttributionNoDoubleCount() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let mon = date(2027, 1, 4, 9, 0)
        let planStore = PlanStore(home: home)
        let project = try PlanFacet.local("技术专题写作")
        var taskA = PlanItem(title: "任务 A", origin: .local, planned: mon, project: project, actualMinutes: 50)
        taskA.workLog = PlanWorkLog(sessions: [
            PlanWorkSession(kind: .manual, spans: [
                PlanWorkSpan(start: date(2027, 1, 4, 10, 0), end: date(2027, 1, 4, 10, 50))
            ])
        ])
        let taskOther = PlanItem(title: "项目其他候选任务", origin: .local, planned: mon, project: project)
        try planStore.save(taskA, replacing: nil)
        try planStore.save(taskOther, replacing: nil)

        let goalStore = GoalStore(home: home, clock: { mon })
        let cycle = try goalStore.createCycleDraft(title: "Q1", startDate: mon, executionWeeks: 12, timeZone: shanghai)
        let g1 = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id, title: "目标一", expectedOutcome: "产出", acceptanceCriteria: "验收",
            targetWeek: 12, primaryMetric: GoalMetric(name: "篇数", kind: .count, unit: "篇", targetCount: 6),
            linkedProjectIDs: [project.id]
        ))
        let g2 = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id, title: "目标二", expectedOutcome: "沉淀", acceptanceCriteria: "验收",
            targetWeek: 12, primaryMetric: GoalMetric(name: "篇数", kind: .count, unit: "篇", targetCount: 3),
            linkedProjectIDs: [project.id]
        ))
        _ = try goalStore.activateCycle(cycle.id)

        // Link taskA as primary to g1 and secondary contributor to g2
        _ = try goalStore.linkTask(taskA, toGoal: g1.id, isPrimary: true, candidateWeekIndex: 1)
        _ = try goalStore.linkTask(taskA, toGoal: g2.id, isPrimary: false, candidateWeekIndex: 1)

        // Project other tasks remain candidates only (not automatically linked)
        #expect(goalStore.links(for: cycle.id).map(\.taskID).allSatisfy { $0 == taskA.id })

        let windows = try GoalCycleCalendar.windows(for: cycle)
        let snaps = try GoalStore.taskSnapshots(
            from: planStore.items, preferences: planStore.preferences, catalog: nil,
            omniEnabled: false, mountedLibraryIDs: nil, weekWindow: windows[0], now: date(2027, 1, 10, 12, 0)
        )
        let agg = try GoalSettlementEngine.aggregateCycle(
            cycle: cycle, commitments: [], settlements: [], links: goalStore.links,
            weeklyTasksByIndex: [1: snaps], now: date(2027, 1, 10, 12, 0)
        )
        let w1 = try #require(agg.points.first(where: { $0.weekIndex == 1 }))
        #expect(w1.goalActualMinutesByGoalID[g1.id] == 50)
        #expect(w1.goalActualMinutesByGoalID[g2.id] == nil)
        #expect(w1.totalActualMinutes == 50)
    }

    @Test("A08 在目标详情关联和解除同一项目，只有显式选中的任务建立关联，范围变化阻止旧操作")
    func projectChoicesAndMembership() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = date(2027, 1, 4)
        let plans = PlanStore(home: home)
        let goals = GoalStore(home: home, clock: { now })
        let draft = try goals.createTwelveWeekTemplateDraft(startDate: now, timeZone: shanghai)
        let first = draft.starterGoal.id
        let second = try goals.addGoal(GoalItem(cycleID: draft.cycle.id, title: "另一成果",
            expectedOutcome: "完成", acceptanceCriteria: "已核验", targetWeek: 12,
            primaryMetric: GoalMetric(name: "交付", kind: .count, unit: "件", targetCount: 2))).id
        let project = try PlanFacet.local("合成项目")
        try plans.save(PlanItem(title: "样本甲", project: project), replacing: nil)
        try plans.save(PlanItem(title: "样本乙", project: project), replacing: nil)
        let initial = plans.items
        func choices(_ id: UUID) throws -> [GoalDetailAssociations.Project] {
            let goal = try #require(goals.goals.first { $0.id == id })
            return try GoalDetailAssociations.projects(in: plans, goal: goal, omniEnabled: false, mounted: [])
        }
        func update(_ option: GoalDetailAssociations.Project, _ id: UUID, _ revision: UUID) throws {
            try GoalDetailAssociations.toggle(option, goalID: id, goals: goals, plans: plans,
                goalRevision: revision, planRevision: plans.generation, omniEnabled: false, mounted: [])
        }
        let options = try choices(first)
        #expect(options.count == 1)
        let entry = try #require(options.first)
        #expect(entry.id == project.id && !entry.linked)
        let initialRevision = goals.generation
        try update(entry, first, initialRevision)
        #expect(throws: Problem.self) { try update(entry, second, initialRevision) }
        try update(entry, second, goals.generation)
        #expect(goals.links.isEmpty && goals.commitments.isEmpty)
        let task = try #require(initial.first)
        let explicit = try goals.linkTask(task, toGoal: first, isPrimary: true)
        let linked = try #require(try choices(first).first)
        #expect(linked.linked)
        try update(linked, first, goals.generation)
        let reloaded = GoalStore(home: home, clock: { now })
        #expect(reloaded.goals.first { $0.id == first }?.linkedProjectIDs == [])
        #expect(reloaded.goals.first { $0.id == second }?.linkedProjectIDs == [project.id])
        #expect(reloaded.links == [explicit] && plans.items == initial)
        var prefs = plans.preferences
        prefs.workScope = PlanWorkScope(excludedProjects: [project.id])
        try plans.configure(prefs)
        let hidden = try choices(second)
        #expect(hidden.isEmpty)
        #expect(throws: Problem.self) { try update(linked, second, goals.generation) }
        #expect(goals.generation == reloaded.generation)
    }

    @Test("只有完整载入且全量范围内已删除的纯本机任务可匿名解除，原周承诺和历史关联保留")
    func unlinkDeletedLocalOnly() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = date(2027, 1, 4)
        let goals = GoalStore(home: home, clock: { now })
        let plans = PlanStore(home: home)
        let draft = try goals.createTwelveWeekTemplateDraft(startDate: now, timeZone: shanghai)
        let cycle = try goals.activateCycle(draft.cycle.id)
        let goalID = draft.starterGoal.id
        let unknown = GoalTaskLink(cycleID: cycle.id, goalID: goalID, taskID: UUID(),
                                   reviewIdentity: UUID(), origin: .local)
        #expect(GoalDetailAssociations.deletedLocalLinks([unknown], in: plans).isEmpty)
        let project = try PlanFacet.local("本机计划")
        try plans.save(PlanItem(title: "仅本机", project: project), replacing: nil)
        let item = try #require(plans.items.first)
        let link = try goals.linkTask(item, toGoal: goalID, isPrimary: true)
        let commitment = try goals.confirmCommitments(cycleID: cycle.id, weekIndex: 1, drafts: [
            GoalCommitmentDraftItem(goalID: goalID, taskID: item.id, reviewIdentity: item.reviewIdentity)
        ], tasks: [GoalTaskSnapshot(id: item.id)])
        #expect(GoalDetailAssociations.deletedLocalLinks([link], in: plans).isEmpty)
        var prefs = plans.preferences
        prefs.workScope = PlanWorkScope(excludedProjects: [project.id])
        try plans.configure(prefs)
        #expect(GoalDetailAssociations.deletedLocalLinks([link, unknown], in: plans).isEmpty)
        prefs.workScope = .init()
        try plans.configure(prefs)
        let before = plans.generation
        try plans.remove(item)
        let remote = GoalTaskLink(cycleID: cycle.id, goalID: goalID, taskID: UUID(),
                                  reviewIdentity: UUID(), origin: .omniFocus)
        var fromNote = link
        fromNote.sourceDocumentKey = GoalDocumentRef(library: UUID(), document: UUID())
        let eligible = GoalDetailAssociations.deletedLocalLinks([link, remote, fromNote], in: plans)
        #expect(eligible == [link])
        #expect(throws: Problem.self) {
            try GoalDetailAssociations.unlinkDeleted(link, goals: goals, plans: plans,
                goalRevision: goals.generation, planRevision: before)
        }
        try GoalDetailAssociations.unlinkDeleted(link, goals: goals, plans: plans,
            goalRevision: goals.generation, planRevision: plans.generation)
        let reloaded = GoalStore(home: home, clock: { now })
        #expect(reloaded.links(for: cycle.id).isEmpty)
        #expect(reloaded.links.first?.id == link.id && reloaded.links.first?.unlinkedAt != nil)
        #expect(reloaded.commitments == commitment)
    }

    // MARK: - A10: Task created, goal link write fails, retry links original task without duplication

    @Test("A10: 本地任务已创建但目标关联写入失败，恢复后重试使用原任务标识补全，不建第二份任务")
    func partialFailureRetryLinksOriginalTask() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let now = date(2027, 1, 4, 9, 0)
        let planStore = PlanStore(home: home)
        let goalStore = GoalStore(home: home, clock: { now })
        let cycle = try goalStore.createCycleDraft(title: "Q1", startDate: now, executionWeeks: 12, timeZone: shanghai)
        let goal = try goalStore.addGoal(GoalItem(
            cycleID: cycle.id, title: "写文章", expectedOutcome: "6篇", acceptanceCriteria: "复现",
            targetWeek: 12, primaryMetric: GoalMetric(name: "篇数", kind: .count, unit: "篇", targetCount: 6)
        ))

        // Inject failure on goal archive save during createLocalTaskAndLink
        goalStore.beforeCommitHook = { throw Problem("模拟目标归档写入中断") }
        let failed = goalStore.createLocalTaskAndLink(title: "独立复现实验", estimatedMinutes: 60, toGoal: goal.id, candidateWeekIndex: 1, in: planStore)
        #expect(failed.task != nil)
        #expect(failed.receipt.primaryArtifactStatus == .succeeded)
        #expect(failed.receipt.linkArtifactStatus == .failedRetryable)
        #expect(failed.receipt.needsLinkRetry)
        #expect(planStore.items.count == 1)
        #expect(goalStore.links(for: cycle.id).isEmpty)

        // Clear fault and retry ONLY the missing link
        goalStore.beforeCommitHook = nil
        let recovered = try goalStore.retryMissingTaskLinks(receipt: failed.receipt, toGoal: goal.id, candidateWeekIndex: 1, in: planStore)
        #expect(recovered.linkArtifactStatus == .succeeded)
        #expect(planStore.items.count == 1) // No duplicate task created!
        #expect(goalStore.links(for: cycle.id).count == 1)
        #expect(goalStore.links(for: cycle.id)[0].taskID == failed.task?.id)
    }

    // MARK: - D01, D03, D04: Concurrency conflict, corrupted/future/locked/oversized archive, backup failure

    @Test("D01/D03/D04: 双窗口并发冲突保护、损坏/未来版本/锁占用不阻断普通计划、升级备份失败中止升级")
    func archiveSafetyConcurrencyAndBackupGuards() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let now = date(2027, 1, 4, 9, 0)
        let planStore = PlanStore(home: home)
        try planStore.save(PlanItem(title: "常规计划任务", planned: now), replacing: nil)

        // D01: Two windows load the same revision; window A commits first, window B gets stale error
        let winA = GoalStore(home: home, clock: { now })
        let cycle = try winA.createCycleDraft(title: "并发测试周期", startDate: now, executionWeeks: 12, timeZone: shanghai)
        let goal = try winA.addGoal(GoalItem(
            cycleID: cycle.id, title: "目标", expectedOutcome: "结果", acceptanceCriteria: "验收",
            targetWeek: 12, primaryMetric: GoalMetric(name: "篇", kind: .count, unit: "篇", targetCount: 2)
        ))
        _ = try winA.activateCycle(cycle.id)

        let winB = GoalStore(home: home, clock: { now })
        let snapRev = winB.generation
        let task = try #require(planStore.items.first)
        let snap = GoalTaskSnapshot(id: task.id)
        let draft = [GoalCommitmentDraftItem(goalID: goal.id, taskID: task.id, reviewIdentity: task.reviewIdentity)]

        // Window A commits week 1 commitment
        _ = try winA.confirmCommitments(cycleID: cycle.id, weekIndex: 1, drafts: draft, tasks: [snap], expectedRevision: snapRev)
        // Window B tries to commit with stale revision -> rejected without overwriting A
        #expect(throws: Problem.self) {
            _ = try winB.confirmCommitments(cycleID: cycle.id, weekIndex: 1, drafts: draft, tasks: [snap], expectedRevision: snapRev)
        }

        // D04: Upgrade backup verification & halt on backup failure
        let archive = GoalArchive(home: home)
        let validSnap = try archive.read()
        #expect(throws: Problem.self) {
            _ = try archive.createVerifiedUpgradeBackup(checking: validSnap) {
                throw GoalCyclePolicy.backupFailed
            }
        }
        let backupResult = try archive.createVerifiedUpgradeBackup(checking: validSnap)
        if case .verified(let count) = backupResult {
            #expect(count > 0)
        } else {
            Issue.record("Expected verified backup")
        }

        // D04: Write interruption leaves previous valid archive intact
        let beforeFaultBytes = try Data(contentsOf: home.appendingPathComponent(GoalArchivePolicy.file))
        winA.beforeCommitHook = { throw Problem("模拟写入空间不足") }
        #expect(throws: Problem.self) {
            _ = try winA.createCycleDraft(title: "中断草稿", startDate: date(2027, 5, 3), executionWeeks: 4, timeZone: shanghai)
        }
        winA.beforeCommitHook = nil
        #expect(try Data(contentsOf: home.appendingPathComponent(GoalArchivePolicy.file)) == beforeFaultBytes)

        // D03: Lock held by another handle blocks writes cleanly
        do {
            let lockFD = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            try #require(lockFD >= 0)
            defer { close(lockFD) }
            try #require(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
            defer { flock(lockFD, LOCK_UN) }
            #expect(throws: Problem.self) {
                _ = try winA.createCycleDraft(title: "锁冲突", startDate: date(2027, 5, 3), executionWeeks: 4, timeZone: shanghai)
            }
        }
        #expect(try Data(contentsOf: home.appendingPathComponent(GoalArchivePolicy.file)) == beforeFaultBytes)

        // D03: Future unknown schema rejected & original bytes retained; ordinary PlanStore still loads!
        let goalPath = home.appendingPathComponent(GoalArchivePolicy.file)
        let futurePayload = Data(#"{"schema":999,"revisionID":"00000000-0000-0000-0000-000000000001","cycles":[],"goals":[],"observations":[],"links":[],"commitments":[],"settlements":[],"reviews":[]}"#.utf8)
        try futurePayload.write(to: goalPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: goalPath.path)
        let readerFuture = GoalStore(home: home)
        #expect(readerFuture.issue != nil)
        #expect(try Data(contentsOf: goalPath) == futurePayload)
        // Ordinary PlanStore stays completely operational
        let ordinaryPlans = PlanStore(home: home)
        #expect(ordinaryPlans.issue == nil && ordinaryPlans.items.count == 1)
        let ordinary = PlanItem(title: "新版本目标档旁的本机任务", planned: now)
        try ordinaryPlans.save(ordinary, replacing: nil)
        #expect(try Data(contentsOf: goalPath) == futurePayload)

        // D03: Corrupted JSON rejected & original bytes retained
        let corrupt = Data("{bad json".utf8)
        try corrupt.write(to: goalPath)
        let readerCorrupt = GoalStore(home: home)
        #expect(readerCorrupt.issue != nil)
        #expect(throws: Problem.self) {
            _ = try readerCorrupt.createCycleDraft(title: "不能覆盖损坏档案", startDate: now)
        }
        let monday = try WeekPolicy.decode("2027-01-04")
        let notes = WeekNotes(summary: "普通周复盘独立保存")
        try ordinaryPlans.saveWeek(start: monday, notes: notes, version: ordinaryPlans.generation)
        let reloadedPlans = PlanStore(home: home)
        #expect(reloadedPlans.issue == nil)
        #expect(reloadedPlans.items.contains(where: { $0.id == ordinary.id }))
        #expect(reloadedPlans.weeks.first(where: { $0.start == monday })?.notes == notes)
        #expect(try Data(contentsOf: goalPath) == corrupt)
    }
}
