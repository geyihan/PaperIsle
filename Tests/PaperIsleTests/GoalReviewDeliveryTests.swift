import Foundation
import IsleCore
import IslePlanning
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor @Suite(.serialized)
struct GoalReviewDeliveryTests {
    private enum Case {
        static let monday = "2027-01-04"
        static let deadline: Duration = .seconds(30)
        static let poll: Duration = .milliseconds(10)
        static let weeks = 4
    }

    private func temporaryHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func addGoal(_ title: String, to cycle: GoalCycle, in store: GoalStore) throws -> GoalItem {
        try store.addGoal(GoalItem(
            cycleID: cycle.id, title: title, expectedOutcome: "一项", acceptanceCriteria: "已复核",
            targetWeek: cycle.executionWeeks, primaryMetric: GoalMetric(name: "数量", kind: .count, unit: "项", targetCount: 1)
        ))
    }

    @Test("复盘保存沿用屏幕预览，关联失败后重开仍只保存一份笔记")
    func reviewedWorkspaceExportAndRecovery() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        try LocalState(examples: false).save(to: files.settings)
        let model = Workspace(files: files)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        model.launch()
        let deadline = ContinuousClock.now + Case.deadline
        while model.inProgress || model.busySearching || model.indexStatus == .working {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: Case.poll)
        }
        let shelf = try #require(model.writable.first)
        let start = try WeekPolicy.decode(Case.monday)
        let goals = GoalStore(home: home, clock: { start })
        let cycle = try goals.createCycleDraft(title: "回看", startDate: start, executionWeeks: Case.weeks)
        _ = try addGoal("投递", to: cycle, in: goals)
        _ = try goals.activateCycle(cycle.id)
        var form = GoalReviewPreviewOptions(from: nil)
        form.lessonsText = "人工复核的经验"
        let initial = GoalReviewRequest(cycleID: cycle.id, model: model, plans: model.plans, store: goals, target: shelf)
        let stale = try await initial.makePreview(store: goals, plans: model.plans, options: form)
        try model.plans.save(PlanItem(title: "计划已改"), replacing: nil)
        await #expect(throws: GoalReviewExportError.scopeChanged) {
            _ = try await GoalReviewNoteExporter.exportViaWorkspace(
                preview: stale, targetLibraryID: shelf.id, workspace: model, goalStore: goals, planStore: model.plans)
        }
        #expect(model.writable.first?.library.documents.isEmpty == true)
        let current = GoalReviewRequest(cycleID: cycle.id, model: model, plans: model.plans, store: goals, target: shelf)
        let accepted = try await current.makePreview(store: goals, plans: model.plans, options: form)
        goals.beforeCommitHook = { throw Problem("模拟关联失败") }
        let failed = try await GoalReviewNoteExporter.exportViaWorkspace(
            preview: accepted, targetLibraryID: shelf.id, workspace: model, goalStore: goals, planStore: model.plans)
        try #require(failed.needsLinkRetry)
        let reloaded = GoalStore(home: home, clock: { start })
        let pending = try GoalReviewDelivery.read(cycleID: cycle.id, home: home)
        let delivery = try #require(pending)
        #expect(delivery.key == failed.savedNoteKey)
        #expect(model.materialEntry(delivery.key)?.doc.body == accepted.markdown)
        let destination = try #require(model.writable.first)
        let retry = GoalReviewRequest(cycleID: cycle.id, model: model, plans: model.plans, store: reloaded, target: destination)
        let repeated = try await retry.makePreview(store: reloaded, plans: model.plans, options: form)
        await #expect(throws: GoalReviewExportError.pendingDelivery) {
            _ = try await GoalReviewNoteExporter.exportViaWorkspace(
                preview: repeated, targetLibraryID: destination.id, workspace: model, goalStore: reloaded, planStore: model.plans)
        }
        let linked = try GoalReviewNoteExporter.retryAttachNote(receipt: failed, cycleID: cycle.id, goalStore: reloaded)
        #expect(!linked.needsLinkRetry)
        #expect(reloaded.reviewRecord(for: cycle.id)?.lessonsText == form.lessonsText)
        #expect(reloaded.reviewRecord(for: cycle.id)?.exportedNoteKey == GoalDocumentRef(delivery.key))
        #expect(try GoalReviewDelivery.read(cycleID: cycle.id, home: home) == nil)
        let library = try LibraryStore.load(at: shelf.library.root)
        #expect(library.documents.count == 1)
    }

    @Test("共享任务仅继承第二个目标，草稿写入失败不遗留部分关联")
    func inheritSecondaryGoalAtomically() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        var now = try WeekPolicy.decode(Case.monday)
        let goals = GoalStore(home: home, clock: { now })
        let plans = PlanStore(home: home)
        let cycle = try goals.createCycleDraft(title: "旧周期", startDate: now, executionWeeks: Case.weeks)
        let first = try addGoal("甲", to: cycle, in: goals)
        let second = try addGoal("乙", to: cycle, in: goals)
        _ = try goals.activateCycle(cycle.id)
        let shared = PlanItem(title: "共享行动")
        try plans.save(shared, replacing: nil)
        _ = try goals.linkTask(shared, toGoal: first.id, isPrimary: true)
        _ = try goals.linkTask(shared, toGoal: second.id, isPrimary: false)
        now = try GoalCycleCalendar.executionBounds(for: cycle).endExclusive
        try goals.archiveCycle(cycle.id)
        let snapshots = try GoalStore.taskSnapshots(
            from: plans.items, preferences: plans.preferences, catalog: nil, omniEnabled: false,
            mountedLibraryIDs: [], weekWindow: nil, now: now)
        func inherit() throws -> GoalInheritanceResult {
            try GoalCycleInheritanceEngine.createInheritedDraft(
                from: cycle.id, newTitle: "下期", newStartDate: now, selectedGoalIDs: [second.id],
                includeMilestones: true, includeStrategies: true, selectedTaskIDs: [shared.id],
                items: plans.items, snapshots: snapshots, in: goals)
        }
        let before = goals.generation
        goals.beforeCommitHook = { throw Problem("模拟归档失败") }
        #expect(throws: Problem.self) { _ = try inherit() }
        #expect(GoalStore(home: home).generation == before)
        goals.beforeCommitHook = nil
        let inherited = try inherit()
        #expect(inherited.createdGoals.map(\.title) == [second.title])
        #expect(inherited.carriedLinks.map(\.taskID) == [shared.id])
        #expect(inherited.carriedLinks.first?.goalID == inherited.createdGoals.first?.id)
        #expect(inherited.skippedRows.isEmpty)
    }
}
