import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
struct GoalWeekReadoutTests {
    private enum Sample {
        static let monday = "2027-01-04"
        static let weeks = 2
        static let remote = "remote-goal-evidence"
        static let project = "goal-project"
    }

    private func preview(_ document: GoalArchiveDocument, cycle: GoalCycle, items: [PlanItem],
                         preferences: PlanPreferences, now: Date) throws -> GoalReviewPreview {
        var options = GoalReviewPreviewOptions(from: nil)
        options.sections = [.finalOutcomes, .projectsAndMaterials, .timeGaps]
        options.includeTaskTitles = true
        return try GoalReviewMarkdownBuilder.buildPreview(
            cycle: cycle, goals: document.goals, observations: document.observations, links: document.links,
            commitments: document.commitments, settlements: document.settlements, items: items,
            preferences: preferences, catalog: nil, omniEnabled: true, mountedLibraryIDs: [],
            planGeneration: UUID(), goalGeneration: document.revisionID, options: options,
            targetLibraryID: nil, targetLibraryName: nil, targetLibraryIsSharedOrEditable: false, now: now)
    }

    @Test("外部成果仅有来源标识时，排除项目或旧任务失联均隐藏周进度")
    func observationRequiresVisibleRemoteSource() async throws {
        try await WorkspaceTestStartup.run { files in
            var local = LocalState(examples: false)
            var extensions = ExtensionPreferences()
            extensions.set(.omniFocus, enabled: true)
            local.extensions = extensions
            try local.save(to: files.settings)
        } operation: { model, _ in
            try #require(model.omniEnabled && model.extensions.refresh == .manual)
            let now = try WeekPolicy.decode(Sample.monday)
            let goals = GoalStore(home: model.goals.home, clock: { now })
            let draft = try goals.createTwelveWeekTemplateDraft(startDate: now)
            let goal = draft.starterGoal
            let cycle = try goals.activateCycle(draft.cycle.id)
            let windows = try GoalCycleCalendar.windows(for: cycle)
            let week = try #require(windows.first)
            _ = try goals.recordObservation(GoalObservation(
                cycleID: cycle.id, goalID: goal.id, metricID: goal.primaryMetric.id, kind: .deliverable,
                deliverableKey: "阶段成果", effectiveAt: now, recordedAt: now, verdict: .passed,
                evidenceSummary: "核验通过", sourceOrigin: .omniFocus, remoteSourceID: Sample.remote))
            let project = PlanFacet(id: Sample.project, path: ["外部样例"])
            let item = PlanItem(title: "项目行动", origin: .omniFocus, project: project, remoteID: Sample.remote)
            let key = GoalWeekReadout.Key(model: model, store: model.plans, goalStore: goals, cycle: cycle, week: week)
            let current = goals.document
            func read(_ task: PlanItem, preferences: PlanPreferences) throws -> GoalWeekReadout {
                try GoalWeekReadout(key: key, cycle: cycle, document: current, items: [task],
                                    preferences: preferences, catalog: nil, now: now, detailed: true)
            }
            let initial = try read(item, preferences: PlanPreferences())
            #expect(initial.evaluations[goal.id] != nil)
            var restricted = PlanPreferences()
            restricted.workScope.excludedProjects.insert(project.id)
            #expect(throws: Problem.self) { _ = try read(item, preferences: restricted) }
            var missing = item
            missing.missing = true
            #expect(throws: Problem.self) { _ = try read(missing, preferences: PlanPreferences()) }
            let hidden = try preview(goals.document, cycle: cycle, items: [item], preferences: restricted, now: now)
            #expect(hidden.hasRestrictedContent && hidden.aggregate.points.isEmpty)
        }
    }

    @Test("仅由里程碑引用的任务退出范围，复盘正文和可反推的汇总同时隐藏")
    func milestoneRequiresVisibleTask() throws {
        let project = try PlanFacet.local("验收")
        let task = PlanItem(title: "里程碑依据", project: project)
        let cycle = GoalCycle(title: "成果周期", startWeekKey: Sample.monday, executionWeeks: Sample.weeks,
                              status: .active, checkpointWeeks: [])
        let windows = try GoalCycleCalendar.windows(for: cycle)
        let week = try #require(windows.first)
        let node = GoalMilestone(weekIndex: week.index, title: "节点", verdict: .passed,
                                 verifiedAt: week.lastDay, linkedTaskID: task.id)
        let goal = GoalItem(cycleID: cycle.id, title: "样例目标", expectedOutcome: "交付",
                            acceptanceCriteria: "完成", targetWeek: week.index,
                            primaryMetric: GoalMetric(name: "节点", kind: .milestone), milestones: [node])
        let doc = GoalArchiveDocument(cycles: [cycle], goals: [goal])
        try doc.validate()
        let shown = try preview(doc, cycle: cycle, items: [task], preferences: PlanPreferences(), now: week.lastDay)
        #expect(!shown.hasRestrictedContent && shown.markdown.contains(goal.title))
        var narrowed = PlanPreferences()
        narrowed.workScope.excludedProjects.insert(project.id)
        let hidden = try preview(doc, cycle: cycle, items: [task], preferences: narrowed, now: week.lastDay)
        #expect(hidden.hasRestrictedContent && hidden.markdown == GoalCyclePolicy.restrictedSummaryNotice)
        #expect(hidden.aggregate.points.isEmpty)
    }

    @Test("纯本机任务删除并解关联后可核对原周，范围排除与仍有承诺不能当成删除")
    func detachedLocalHistory() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let plans = model.plans
        var now = try WeekPolicy.decode(Sample.monday)
        let goals = GoalStore(home: home, clock: { now })
        let draft = try goals.createTwelveWeekTemplateDraft(startDate: now)
        let goal = draft.starterGoal
        let cycle = try goals.activateCycle(draft.cycle.id)
        let windows = try GoalCycleCalendar.windows(for: cycle)
        let week = try #require(windows.first)
        let project = try PlanFacet.local("归属")
        let task = PlanItem(title: "仅供关联的本机任务", project: project)
        try plans.save(task, replacing: nil)
        let link = try goals.linkTask(task, toGoal: goal.id, isPrimary: true)
        now = week.lastDay
        func read(_ document: GoalArchiveDocument, preferences: PlanPreferences = .init()) throws -> GoalWeekReadout {
            let key = GoalWeekReadout.Key(model: model, store: plans, goalStore: goals, cycle: cycle, week: week)
            return try GoalWeekReadout(key: key, cycle: cycle, document: document, items: plans.items,
                                       preferences: preferences, catalog: nil, now: now, detailed: true)
        }
        let active = goals.document
        try goals.unlinkTask(linkID: link.id)
        var narrowed = PlanPreferences()
        narrowed.workScope.excludedProjects.insert(project.id)
        #expect(throws: Problem.self) { _ = try read(goals.document, preferences: narrowed) }
        let hidden = try preview(goals.document, cycle: cycle, items: plans.items, preferences: narrowed, now: now)
        #expect(hidden.hasRestrictedContent)
        try plans.remove(task)
        #expect(throws: Problem.self) { _ = try read(active) }
        let result = try read(goals.document)
        #expect(result.visibleTasks.isEmpty && result.totalMinutes == .zero)
        let clean = try preview(goals.document, cycle: cycle, items: plans.items, preferences: plans.preferences, now: now)
        #expect(!clean.hasRestrictedContent && !clean.markdown.contains(task.title))
        var committed = goals.document
        committed.commitments.append(GoalWeekCommitment(
            cycleID: cycle.id, weekIndex: week.index, weekKey: week.weekKey, goalID: goal.id,
            goalVersion: goal.version, taskID: task.id, reviewIdentity: task.reviewIdentity, origin: .local,
            confirmedAt: week.start, effectiveStart: week.start, effectiveEnd: week.endExclusive,
            cycleTimeZoneID: cycle.timeZoneID))
        #expect(throws: Problem.self) { _ = try read(committed) }
    }

    @Test("阶段验收经存储后才兑现，结算后权限收缩不能显示原分数")
    func deliveredThenRestricted() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let plans = model.plans
        let project = try PlanFacet.local("阶段")
        let item = PlanItem(title: "整项未完", project: project)
        try plans.save(item, replacing: nil)
        var now = try WeekPolicy.decode("2027-01-04")
        let goals = GoalStore(home: home, clock: { now })
        let draft = try goals.createCycleDraft(title: "阶段验收", startDate: now, executionWeeks: 4, timeZone: .current)
        let goal = try goals.addGoal(GoalItem(cycleID: draft.id, title: "交付", expectedOutcome: "一项",
            acceptanceCriteria: "已复核", targetWeek: 4, primaryMetric: GoalMetric(name: "成果", kind: .count, unit: "项", targetCount: 1)))
        let cycle = try goals.activateCycle(draft.id)
        let windows = try GoalCycleCalendar.windows(for: cycle)
        let win = try #require(windows.first)
        func read() throws -> GoalWeekReadout {
            let key = GoalWeekReadout.Key(model: model, store: plans, goalStore: goals, cycle: cycle, week: win)
            return try GoalWeekReadout(key: key, cycle: cycle, document: goals.document, items: plans.items,
                                       preferences: plans.preferences, catalog: nil, now: now, detailed: true)
        }
        let first = try read()
        let commits = try goals.confirmCommitments(cycleID: cycle.id, weekIndex: win.index, drafts: [
            GoalCommitmentDraftItem(goalID: goal.id, taskID: item.id, reviewIdentity: item.reviewIdentity,
                condition: .stageDelivery(criteria: "独立验收", requiresEvidence: true))
        ], tasks: first.snapshots)
        let commitment = try #require(commits.first)
        let initial = try read()
        #expect(initial.summary.state.fractionText == "0/1")
        now = win.lastDay
        let proof = GoalStageDeliveryEvidence(occurredAt: now, recordedAt: now, summary: "复核通过")
        try goals.recordStageDelivery(commitmentID: commitment.id, evidence: proof, expectedRevision: initial.key.goals)
        let delivered = try read()
        #expect(delivered.summary.state.fractionText == "1/1")
        #expect(delivered.task(for: commitment)?.status == .todo)
        now = win.endExclusive
        try goals.settleWeek(cycleID: cycle.id, weekIndex: win.index, tasks: delivered.snapshots,
                             expectedRevision: delivered.key.goals)
        let settled = try read()
        #expect(settled.summary.isSettled && settled.summary.state.fractionText == "1/1")
        #expect(throws: GoalCyclePolicy.ValidationError.self) {
            try goals.recordStageDelivery(commitmentID: commitment.id, evidence: GoalStageDeliveryEvidence(
                occurredAt: win.lastDay, recordedAt: now, summary: "迟到的提交"))
        }
        var restricted = plans.preferences
        restricted.workScope.excludedProjects.insert(project.id)
        try plans.configure(restricted)
        #expect(throws: Problem.self) {
            try settled.key.validate(model: model, store: plans, goalStore: goals, cycle: cycle)
        }
        #expect(throws: Problem.self) { _ = try read() }
    }

    @Test("复盘通过来源与实例定位原任务，未计时数仅含当周完成项")
    func originalInstanceAndUnloggedWindow() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let start = try WeekPolicy.decode("2027-01-04")
        let goals = GoalStore(home: home, clock: { start })
        let draft = try goals.createCycleDraft(title: "周记录", startDate: start, executionWeeks: 2, timeZone: .current)
        let goal = try goals.addGoal(GoalItem(cycleID: draft.id, title: "校验", expectedOutcome: "交付",
            acceptanceCriteria: "复核", targetWeek: 2, primaryMetric: GoalMetric(name: "进度", kind: .count, unit: "项", targetCount: 1)))
        let cycle = try goals.activateCycle(draft.id)
        let windows = try GoalCycleCalendar.windows(for: cycle)
        let week = try #require(windows.first)
        let key = GoalWeekReadout.Key(model: model, store: model.plans, goalStore: goals, cycle: cycle, week: week)
        let source = UUID()
        let old = PlanItem(reviewID: source, title: "已完成的原实例", status: .done, completed: week.lastDay)
        let next = PlanItem(id: source, reviewID: UUID(), title: "下一次", status: .done, completed: week.endExclusive)
        let commitment = GoalWeekCommitment(cycleID: cycle.id, weekIndex: week.index, weekKey: week.weekKey,
            goalID: goal.id, goalVersion: goal.version, taskID: source, reviewIdentity: source, origin: .local,
            confirmedAt: start, effectiveStart: start, effectiveEnd: week.endExclusive, cycleTimeZoneID: cycle.timeZoneID)
        var doc = goals.document
        doc.commitments.append(commitment)
        let result = try GoalWeekReadout(key: key, cycle: cycle, document: doc, items: [next, old],
            preferences: PlanPreferences(), catalog: nil, now: week.endExclusive, detailed: true)
        #expect(result.task(for: commitment)?.id == old.id)
        #expect(result.summary.state.fractionText == "1/1")
        #expect(result.unlogged == 1)
    }
}
