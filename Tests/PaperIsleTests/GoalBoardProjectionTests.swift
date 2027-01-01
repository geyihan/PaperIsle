import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

struct GoalBoardProjectionTests {
    @Test("目标筛选同步约束汇总、层级与批量操作，隐藏卡片仍保留在制位置")
    func selectionAppliesBeforeSummaryAndOperations() throws {
        let goal = UUID()
        let library = UUID()
        let parent = PlanItem(title: "章节", key: EntryKey(library: library, document: UUID()))
        let chosen = PlanItem(title: "读书摘要", localParentID: parent.id)
        let other = PlanItem(title: "其他行动")
        let items = [parent, chosen, other]
        let now = Date.now
        let scope = try TaskBoardScope(items: items, catalog: nil, version: UUID(), enabled: false, now: now)
        let link = GoalTaskLink(cycleID: UUID(), goalID: goal, taskID: chosen.id,
                                reviewIdentity: chosen.reviewIdentity, origin: .local)
        let filter = try TaskBoardProjection.GoalFilter(
            goalID: goal, links: [link], items: items,
            scope: PlanWorkScope().resolve(catalog: nil), omniEnabled: false, mountedLibraries: [library])
        let board = try TaskBoardProjection(scope: scope, state: .init(),
                                            period: .init(focus: now, subset: .unscheduled), goalFilter: filter)
        let lane = try #require(board.lanes.first(where: { $0.id == .queue }))
        #expect(Set(lane.all) == [chosen.reviewIdentity, other.reviewIdentity])
        #expect(lane.shown == [chosen.reviewIdentity])
        #expect(lane.outline.rows.map(\.id) == [parent.reviewIdentity, chosen.reviewIdentity])
        #expect(board.displayed == [chosen.reviewIdentity])
        #expect(board.summary.unscheduled == 1)
        let unmounted = try TaskBoardProjection.GoalFilter(
            goalID: goal, links: [link], items: items,
            scope: PlanWorkScope().resolve(catalog: nil), omniEnabled: false, mountedLibraries: [])
        let narrowed = try TaskBoardProjection(scope: scope, state: .init(), goalFilter: unmounted)
        let raw = try #require(scope.cards[chosen.reviewIdentity])
        #expect(raw.parent == parent.title)
        #expect(narrowed.displayCard(raw, in: scope).parent == nil)
        #expect(narrowed.lanes.flatMap { $0.outline.rows }.map(\.id) == [chosen.reviewIdentity])
        #expect(throws: Problem.self) {
            try TaskBoardBatchPlan.complete([other.reviewIdentity], projection: board, scope: scope)
        }
        #expect(throws: Problem.self) {
            try TaskBoardBatchPlan.move([other.reviewIdentity], to: .doing, projection: board)
        }
    }

    @Test("旧期关联按执行实例和来源核对，卸载资料库后不保留失效引用")
    func oldOccurrenceCannotSelectSuccessor() throws {
        let goal = UUID(), cycle = UUID(), library = UUID()
        let originalID = UUID(), oldReview = UUID()
        let successor = PlanItem(id: originalID, reviewID: UUID(), title: "新一期",
                                 origin: .omniFocus, remoteID: "sample")
        let historical = PlanItem(reviewID: oldReview, title: "旧一期", origin: .omniFocus,
                                  status: .done, completed: .now, remoteID: "sample-history")
        let local = PlanItem(title: "库内任务", key: EntryKey(library: library, document: UUID()))
        let source = GoalDocumentRef(library: library, document: UUID())
        let linked = PlanItem(title: "从大纲绑定的已有行动")
        let links = [
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: originalID, reviewIdentity: oldReview,
                         origin: .omniFocus, remoteID: "sample"),
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: local.id, reviewIdentity: local.id, origin: .local),
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: linked.id, reviewIdentity: linked.id,
                         origin: .local, sourceDocumentKey: source)
        ]
        func selected(mounted: Set<UUID>, omni: Bool) throws -> Set<UUID> {
            try TaskBoardProjection.GoalFilter(
                goalID: goal, links: links, items: [successor, historical, local, linked],
                scope: PlanWorkScope().resolve(catalog: nil), omniEnabled: omni, mountedLibraries: mounted
            ).instances
        }
        let all = try selected(mounted: [library], omni: true)
        let withoutLibrary = try selected(mounted: [], omni: true)
        let restricted = try selected(mounted: [], omni: false)
        #expect(all == [oldReview, local.reviewIdentity, linked.reviewIdentity])
        #expect(withoutLibrary == [oldReview])
        #expect(restricted.isEmpty)
    }
}
