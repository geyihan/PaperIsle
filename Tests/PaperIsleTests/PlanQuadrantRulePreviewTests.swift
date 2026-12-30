import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("四象限规则预览")
struct PlanQuadrantRulePreviewTests {
    private func context(items: [PlanItem], today: Date = .now) -> PlanQuadrantRulePreviewContext {
        PlanQuadrantRulePreviewContext(items: items, preferences: .init(), catalog: nil, dependencies: [],
            filter: .init(), query: "", today: today, omniEnabled: false,
            projectDisplay: .automatic, period: nil)
    }

    @Test("预览使用父任务有效截止日且不修改任务")
    func previewUsesEffectiveDueWithoutMutatingSource() throws {
        let important = PlanFacet(id: "important", path: ["重要"])
        let today = try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2026, month: 12, day: 27)))
        let later = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 5, to: today))
        let inherited = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: today))
        let parent = PlanItem(title: "父任务", due: inherited)
        let child = PlanItem(title: "子任务", due: later, tags: [important], localParentID: parent.id)
        let config = PlanQuadrantConfig(classification: .init(mode: .deadline,
            importantTagIDs: [important.id], urgentWithinDays: 2))

        let preview = PlanQuadrantRulePreview.build(context: context(items: [parent, child], today: today), config: config)
        #expect(preview.count(for: .q1) == 1)
        #expect(preview.count(for: .q2) == 0)
        #expect(child.due == later)
    }

    @Test("标签模式按草稿绑定统计未分级任务")
    func tagModeCountsUnassigned() throws {
        let q1 = try PlanFacet.local("重要且紧急")
        let tagged = PlanItem(title: "已分级", tags: [q1])
        let unassigned = PlanItem(title: "未分级")
        let config = PlanQuadrantConfig(tagIDs: [.q1: q1.id])

        let preview = PlanQuadrantRulePreview.build(context: context(items: [tagged, unassigned]), config: config)
        #expect(preview.count(for: .q1) == 1)
        #expect(preview.unassigned == 1)
    }

    @Test("非法规则不产生误导计数")
    func invalidRuleDoesNotProduceCounts() {
        let config = PlanQuadrantConfig(classification: .init(mode: .deadline,
            importantTagIDs: ["invalid id"], urgentWithinDays: 2))
        let preview = PlanQuadrantRulePreview.build(context: context(items: []), config: config)
        #expect(!preview.isValid)
        #expect(preview.count(for: .q1) == 0)
    }
}
