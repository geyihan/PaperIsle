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

    @Test("受限任务不能生成批量完成计划")
    func restrictedCompletion() throws {
        let finished = PlanItem(title: "已完成", status: .done, completed: ActionFixture.now)
        let (scope, projection) = try fixture([finished])
        #expect(throws: Problem.self) {
            try TaskBoardBatchPlan.complete([finished.id], projection: projection, scope: scope)
        }
    }
}
