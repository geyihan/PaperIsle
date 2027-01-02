import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("目标关联改绑至 OmniFocus", .serialized)
struct GoalOmniBindingTests {
    private func withFixture(_ test: (GoalStore, GoalItem, Date) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date.now
        let store = GoalStore(home: home, clock: { now })
        let cycle = try store.createCycleDraft(title: "测试周期", startDate: now)
        let goal = try store.addGoal(GoalItem(cycleID: cycle.id, title: "测试目标", expectedOutcome: "两项",
            acceptanceCriteria: "验收通过", targetWeek: 2, primaryMetric: GoalMetric(name: "数量", kind: .count, unit: "项", targetCount: 2)))
        try test(store, goal, now)
    }

    @Test("保留元数据与历史，拒绝重复关联与有数据原任务")
    func swapPreservesAndRejects() throws {
        try withFixture { store, goal, now in
            let source = PlanItem(title: "本地任务", origin: .local, status: .todo)
            let target = PlanItem(title: "OF 任务", origin: .omniFocus, status: .todo, remoteID: "of-1")
            let linked = try store.linkTask(source, toGoal: goal.id, isPrimary: true, candidateWeekIndex: 1)
            var doc = store.document
            doc.links[0].sourceLine = 7
            doc.links[0].isKeyAction = false
            let old = doc.links[0]
            let swapped = try GoalOmniBinding.swap(oldLink: old, source: source, target: target, in: &doc, at: now)
            #expect(doc.links.count == 2 && doc.links[0].unlinkedAt == now)
            #expect(swapped.taskID == target.id && swapped.reviewIdentity == target.reviewIdentity)
            #expect(swapped.origin == .omniFocus && swapped.isPrimaryGoal && swapped.isActive)
            #expect(swapped.candidateWeekIndex == 1 && swapped.sourceLine == 7 && swapped.isKeyAction == false)
            var badSource = source
            badSource.actualMinutes = 15
            var dataDoc = store.document
            #expect(throws: Problem.self) { try GoalOmniBinding.swap(oldLink: linked, source: badSource, target: target, in: &dataDoc, at: now) }
            var earlyDoc = store.document
            let beforeEarly = earlyDoc
            #expect(throws: (any Error).self) {
                try GoalOmniBinding.swap(oldLink: linked, source: source, target: target, in: &earlyDoc, at: now.addingTimeInterval(-1))
            }
            #expect(earlyDoc == beforeEarly)
            _ = try store.linkTask(target, toGoal: goal.id, isPrimary: true, candidateWeekIndex: 1)
            var dupDoc = store.document
            let beforeDup = dupDoc
            #expect(throws: Problem.self) { try GoalOmniBinding.swap(oldLink: linked, source: source, target: target, in: &dupDoc, at: now) }
            #expect(dupDoc == beforeDup && dupDoc.links.count == 2 && dupDoc.links.allSatisfy(\.isActive))
        }
    }
}
