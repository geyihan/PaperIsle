import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct TaskBoardBatchTests {
    private func fixture(_ items: [PlanItem]) throws -> (TaskBoardScope, TaskBoardProjection) {
        let scope = try TaskBoardScope(items: items, catalog: nil, version: UUID(), enabled: false,
                                       now: ActionFixture.now)
        return (scope, try TaskBoardProjection(scope: scope, state: .init()))
    }

    @Test("批量移动按看板顺序稳定排序并记录来源，不写入外部计划")
    func moveIsDeterministicAndPure() throws {
        let first = PlanItem(title: "第一项")
        var second = PlanItem(title: "第二项")
        second.status = .doing
        let (scope, projection) = try fixture([first, second])
        let plan = try TaskBoardBatchPlan.move([second.id, first.id], to: .review, projection: projection)
        #expect(plan.kind == .move)
        #expect(plan.ids == [first.id, second.id])
        #expect(plan.source[first.id] == .queue)
        #expect(plan.source[second.id] == .doing)
        #expect(plan.destination == .review)
        #expect(plan.targetStatus == nil)
        #expect(scope.cards[first.id]?.item == first)
        #expect(projection.location[first.id] == .queue)
    }

    @Test("批量完成只返回本地活动任务和目标状态")
    func completionPlan() throws {
        let first = PlanItem(title: "第一项")
        let second = PlanItem(title: "第二项")
        let (scope, projection) = try fixture([second, first])
        let plan = try TaskBoardBatchPlan.complete([first.id, second.id], projection: projection, scope: scope)
        #expect(plan.kind == .complete)
        #expect(plan.ids == [second.id, first.id])
        #expect(plan.destination == nil)
        #expect(plan.targetStatus == .done)
    }

    private enum GroupedMoveFixture {
        static let parentA = "父任务 A"
        static let parentB = "父任务 B"
        static let childA1 = "A1"
        static let childB1 = "B1"
        static let childA2 = "A2"
    }

    @Test("同列按父任务分组渲染时，批量移动按渲染顺序生成计划并保持目标列顺序")
    func moveFollowsRenderedGroupOrder() throws {
        let parentA = PlanItem(title: GroupedMoveFixture.parentA)
        let parentB = PlanItem(title: GroupedMoveFixture.parentB)
        let childA1 = PlanItem(title: GroupedMoveFixture.childA1, status: .doing, localParentID: parentA.id)
        let childB1 = PlanItem(title: GroupedMoveFixture.childB1, status: .doing, localParentID: parentB.id)
        let childA2 = PlanItem(title: GroupedMoveFixture.childA2, status: .doing, localParentID: parentA.id)

        let (scope, projection) = try fixture([parentA, parentB, childA1, childB1, childA2])
        let initialDoing = try #require(projection.lanes.first { $0.id == .doing })
        #expect(initialDoing.shown == [childA1.id, childB1.id, childA2.id])
        #expect(initialDoing.outline.cardIDs(collapsed: []) == [childA1.id, childA2.id, childB1.id])

        let plan = try TaskBoardBatchPlan.move([childB1.id, childA2.id], to: .review, projection: projection)
        let sameOrderPlan = try TaskBoardBatchPlan.move([childA2.id, childB1.id], to: .review, projection: projection)
        #expect(plan.ids == [childA2.id, childB1.id])
        #expect(sameOrderPlan.ids == [childA2.id, childB1.id])
        #expect(plan.source == [childA2.id: .doing, childB1.id: .doing])

        var current = projection
        for id in plan.ids {
            let state = try current.moving(id, to: .review, before: nil)
            current = try TaskBoardProjection(scope: scope, state: state)
        }

        let review = try #require(current.lanes.first { $0.id == .review })
        let doing = try #require(current.lanes.first { $0.id == .doing })
        #expect(review.shown == [childA2.id, childB1.id])
        #expect(review.outline.cardIDs(collapsed: []) == [childA2.id, childB1.id])
        #expect(doing.shown == [childA1.id])
        #expect(doing.outline.cardIDs(collapsed: []) == [childA1.id])
    }

    @Test("空选择、重复选择、过期选择和已完成选择都被拒绝")
    func invalidSelection() throws {
        let active = PlanItem(title: "活动")
        let done = PlanItem(title: "完成", status: .done, completed: ActionFixture.now)
        let (_, projection) = try fixture([active, done])
        #expect(throws: Problem.self) { try TaskBoardBatchPlan.move([], to: .review, projection: projection) }
        #expect(throws: Problem.self) { try TaskBoardBatchPlan.move([active.id, active.id], to: .review, projection: projection) }
        #expect(throws: Problem.self) { try TaskBoardBatchPlan.move([UUID()], to: .review, projection: projection) }
        #expect(throws: Problem.self) { try TaskBoardBatchPlan.move([done.id], to: .review, projection: projection) }
    }

    @Test("目标列容量按跨列任务数量核对，同列任务不重复占容量")
    func capacityValidation() throws {
        let first = PlanItem(title: "第一项")
        let second = PlanItem(title: "第二项")
        let third = PlanItem(title: "第三项")
        let (scope, _) = try fixture([first, second, third])
        var state = TaskBoardState()
        state.columns[1].limit = 2
        state.columns[1].positions = [first.id]
        let constrained = try TaskBoardProjection(scope: scope, state: state)
        #expect(try TaskBoardBatchPlan.move([first.id], to: .doing, projection: constrained).ids == [first.id])
        #expect(throws: Problem.self) {
            try TaskBoardBatchPlan.move([second.id, third.id], to: .doing, projection: constrained)
        }
    }

    @Test("下调上限使列超额后，同列仍可排序，不可混入新卡片")
    func reorderAfterLoweringCapacity() throws {
        let first = PlanItem(title: GroupedMoveFixture.childA1)
        let second = PlanItem(title: GroupedMoveFixture.childA2)
        let other = PlanItem(title: GroupedMoveFixture.childB1, status: .doing)
        let (scope, _) = try fixture([first, second, other])
        var state = TaskBoardState()
        let index = try #require(state.columns.firstIndex { $0.id == .queue })
        state.columns[index].limit = TaskBoardPolicy.capacity.lowerBound
        let board = try TaskBoardProjection(scope: scope, state: state)
        let plan = try TaskBoardBatchPlan.move([second.id], to: .queue, projection: board, scope: scope)
        let changed = try board.moving(#require(plan.ids.first), to: .queue, before: first.id)
        #expect(changed.columns[index].positions == [second.id, first.id])
        #expect(throws: Problem.self) {
            try TaskBoardBatchPlan.move([second.id, other.id], to: .queue, projection: board, scope: scope)
        }
    }

    @Test("受限任务不能生成批量完成计划")
    func restrictedCompletion() throws {
        let finished = PlanItem(title: "已完成", status: .done, completed: ActionFixture.now)
        let (scope, projection) = try fixture([finished])
        #expect(throws: Problem.self) {
            try TaskBoardBatchPlan.complete([finished.id], projection: projection, scope: scope)
        }
    }
}
