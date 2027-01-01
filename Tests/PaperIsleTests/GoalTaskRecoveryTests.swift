import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("目标拆解预检与回执恢复", .serialized)
struct GoalTaskRecoveryTests {
    private func withFixture(_ test: (URL, PlanStore, GoalStore, GoalItem, Date) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date.now
        let plans = PlanStore(home: home, weekClock: { now }, weekCatalog: { false })
        let store = GoalStore(home: home, clock: { now })
        let cycle = try store.createCycleDraft(title: "测试周期", startDate: now)
        let goal = try store.addGoal(GoalItem(cycleID: cycle.id, title: "测试目标", expectedOutcome: "两项",
            acceptanceCriteria: "验收通过", targetWeek: 2, primaryMetric: GoalMetric(name: "数量", kind: .count, unit: "项", targetCount: 2)))
        try test(home, plans, store, goal, now)
    }

    @Test("整批计划已提交，关联中断后重读回执，恢复原行和原候选周")
    func restoreOnlyLinks() throws {
        try withFixture { home, plans, store, goal, now in
            let source = GoalDocumentRef(library: UUID(), document: UUID())
            let body = "- 父任务\n  - 子任务"
            var preview = try GoalOutlineParser.parse(text: body, documentKey: source, documentModified: now,
                goalID: goal.id, goalVersion: goal.version, workScopeSignature: "scope")
            preview.rows[0].candidateWeekIndex = 1
            preview.rows[1].candidateWeekIndex = 2
            store.beforeCommitHook = { throw Problem("模拟关联中断") }
            let result = try store.commitOutlinePreview(preview, currentBody: body, currentModified: now,
                libraryName: "测试", planStore: plans, workScopeSignature: "scope")
            try #require(result.receipt.needsLinkRetry)
            #expect(plans.items.count == 2)
            #expect(store.links.isEmpty)
            let reopened = GoalStore(home: home, clock: { now })
            let receipt = try #require(reopened.pendingTaskReceipt(for: goal.id))
            #expect(receipt.id == result.receipt.id)
            let active = PlanStore(home: home, weekClock: { now }, weekCatalog: { false })
            #expect(throws: Error.self) {
                try reopened.retryMissingTaskLinks(receipt: receipt, toGoal: goal.id, in: active,
                                                   visibleItems: active.items, mountedLibraryIDs: [])
            }
            #expect(reopened.links.isEmpty)
            let recovered = try reopened.retryMissingTaskLinks(receipt: receipt, toGoal: goal.id,
                candidateWeekIndex: 3, in: active, visibleItems: active.items, mountedLibraryIDs: [source.library])
            #expect(!recovered.needsLinkRetry)
            #expect(reopened.links.map(\.candidateWeekIndex) == [1, 2])
            #expect(reopened.links.map(\.sourceLine) == [1, 2])
            #expect(reopened.links.allSatisfy { $0.sourceDocumentKey == source })
            #expect(Set(active.items.map(\.id)) == Set(result.createdTaskIDs))
            #expect(GoalStore(home: home).pendingReceipt == nil)
        }
    }

    @Test("取消上级或设置非法周次，提交前拒绝整批写入")
    func invalidParentOrWeekStopsBatch() throws {
        try withFixture { _, plans, store, goal, now in
            let body = "- 父任务\n  - 子任务"
            var preview = try GoalOutlineParser.parse(text: body,
                documentKey: GoalDocumentRef(library: UUID(), document: UUID()), documentModified: now,
                goalID: goal.id, goalVersion: goal.version, workScopeSignature: "scope")
            for invalidWeek in [false, true] {
                preview.rows[0].selected = invalidWeek
                preview.rows[1].candidateWeekIndex = invalidWeek ? .zero : nil
                #expect(throws: GoalCyclePolicy.ValidationError.self) {
                    try store.commitOutlinePreview(preview, currentBody: body, currentModified: now,
                        libraryName: nil, planStore: plans, workScopeSignature: "scope")
                }
                #expect(plans.items.isEmpty && store.links.isEmpty && store.pendingReceipt == nil)
            }
        }
    }
}
