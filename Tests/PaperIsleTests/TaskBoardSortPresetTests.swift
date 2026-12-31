import Foundation
import Testing
@testable import PaperIsle

@Suite("看板排序预设")
struct TaskBoardSortPresetTests {
    @Test("显示排序不改动任务列归属")
    func displaySortPreservesPlacement() throws {
        var later = PlanItem(title: "Zeta")
        later.estimatedMinutes = 30
        var earlier = PlanItem(title: "Alpha")
        earlier.estimatedMinutes = 10
        let scope = try TaskBoardScope(items: [later, earlier], catalog: nil, version: UUID(), enabled: false,
                                       now: .now)
        let manual = try TaskBoardProjection(scope: scope, state: .init())
        let title = try TaskBoardProjection(scope: scope, state: .init(), sort: .title)
        let estimate = try TaskBoardProjection(scope: scope, state: .init(), sort: .estimate)
        #expect(manual.lanes[0].shown == [later.id, earlier.id])
        #expect(title.lanes[0].shown == [earlier.id, later.id])
        #expect(estimate.lanes[0].shown == [earlier.id, later.id])
        #expect(title.location == manual.location)
        #expect(estimate.location == manual.location)
    }

    @Test("非法排序配置回退手动")
    func invalidRawValueFallsBack() {
        #expect(TaskBoardSortPreset.resolve("unknown") == .manual)
        #expect(TaskBoardSortPreset.resolve(TaskBoardSortPreset.planned.rawValue) == .planned)
    }
}
