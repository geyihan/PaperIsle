import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("文件夹任务批量提交与恢复", .serialized)
struct GoalFolderCommitTests {
    @Test("关联中断后重开补齐，不重建、无伪造源并保留原周；非法周与未标记无源拒绝")
    func commitRecoverAndReject() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date.now
        let plans = PlanStore(home: home, weekClock: { now }, weekCatalog: { false })
        let store = GoalStore(home: home, clock: { now })
        let cycle = try store.createCycleDraft(title: "测试周期", startDate: now)
        let goal = try store.addGoal(GoalItem(cycleID: cycle.id, title: "测试目标", expectedOutcome: "两项",
            acceptanceCriteria: "验收通过", targetWeek: 2, primaryMetric: GoalMetric(name: "数量", kind: .count, unit: "项", targetCount: 2)))
        for week in [0, 99] {
            #expect(throws: Error.self) {
                try store.commitFolderRows([.init(title: "甲", selected: true, week: week)],
                    goalID: goal.id, project: nil, planStore: plans,
                    goalRevision: store.generation, planRevision: plans.generation, omniEnabled: false)
            }
        }
        #expect(plans.items.isEmpty)
        let row = GoalPendingTaskLinks.Row(PlanItem(title: "甲", origin: .local, project: nil), week: 1, isNew: true)
        for flag in [Bool?.none, false] {
            #expect(throws: Error.self) {
                try GoalPendingTaskLinks(id: UUID(), goalID: goal.id, cycleID: goal.cycleID,
                    isOutline: true, rows: [row], isFolderBatch: flag).validate()
            }
        }
        let rows = [GoalFolderBreakdownRow(title: "甲", selected: true, week: 1),
                    GoalFolderBreakdownRow(title: "乙", selected: true, week: 2)]
        store.beforeCommitHook = { throw Problem("模拟关联中断") }
        let receipt = try store.commitFolderRows(rows, goalID: goal.id, project: nil, planStore: plans,
            goalRevision: store.generation, planRevision: plans.generation, omniEnabled: false)
        try #require(receipt.needsLinkRetry)
        let createdIDs = Set(plans.items.map(\.id))
        #expect(createdIDs.count == 2 && store.links.isEmpty)
        let reopened = GoalStore(home: home, clock: { now })
        let pending = try #require(reopened.pendingTaskReceipt(for: goal.id))
        #expect(pending.id == receipt.id)
        let active = PlanStore(home: home, weekClock: { now }, weekCatalog: { false })
        let recovered = try reopened.retryMissingTaskLinks(receipt: pending, toGoal: goal.id,
            candidateWeekIndex: 3, in: active, visibleItems: active.items, mountedLibraryIDs: [])
        #expect(!recovered.needsLinkRetry && active.items.count == 2 && Set(active.items.map(\.id)) == createdIDs)
        #expect(reopened.links.map(\.candidateWeekIndex) == [1, 2])
        #expect(reopened.links.allSatisfy { $0.sourceDocumentKey == nil && $0.sourceLine == nil })
    }
}
