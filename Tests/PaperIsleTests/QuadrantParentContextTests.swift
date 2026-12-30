import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("四象限父任务只读上下文")
struct QuadrantParentContextTests {
    @Test("父任务被搜索隐藏时保留安全路径和象限")
    func filteredParentKeepsContext() throws {
        let parentTag = try PlanFacet.local("重要")
        let childTag = try PlanFacet.local("紧急")
        let config = PlanQuadrantConfig(tagIDs: [.q1: parentTag.id, .q2: childTag.id])
        let parent = PlanItem(title: "父任务", tags: [parentTag])
        let child = PlanItem(title: "子任务", tags: [childTag], localParentID: parent.id)
        let request = PlanRequest(version: UUID(), restricted: false, filter: .init(), omniEnabled: false,
            projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(), zone: .current,
            today: PlanPolicy.calendar.startOfDay(for: .now), timeline: false, backlog: .unscheduled)
        let input = PlanQuadrantPage.Input(request: request, config: config, query: child.title, railQuery: "")
        let page = try PlanQuadrantPage(input: input, items: [parent, child], preferences: .init(),
                                        catalog: nil, dependencies: [], pending: false)
        let row = try #require(page.cards[.q2]?.sections.first?.rows.first)
        let context = try #require(page.parentContext(for: row))
        #expect(context.id == parent.id)
        #expect(context.title == parent.title)
        #expect(context.path == [parent.title])
        #expect(context.quadrant == .q1)
        #expect(!context.isVisible)
    }

    @Test("被取消的父任务不提供标题上下文")
    func cancelledParentDoesNotLeakContext() throws {
        let tag = try PlanFacet.local("重要")
        let config = PlanQuadrantConfig(tagIDs: [.q1: tag.id])
        var parent = PlanItem(title: "隐藏父任务", tags: [tag])
        parent.status = .cancelled
        let child = PlanItem(title: "公开子任务", localParentID: parent.id)
        let projection = try PlanQuadrantProjection.build(items: [parent, child], preferences: .init(),
            filter: .init(), catalog: nil, config: config, query: child.title, omniEnabled: false)
        let row = try #require(projection.unassigned.first)
        #expect(row.parentID == nil)
        #expect(row.parentContext == nil)
    }

    @Test("父任务在其他象限时保留只读定位信息")
    func crossQuadrantParentContext() throws {
        let first = PlanFacet(id: "first", path: ["I"])
        let second = PlanFacet(id: "second", path: ["II"])
        let config = PlanQuadrantConfig(tagIDs: [.q1: first.id, .q2: second.id])
        let parent = PlanItem(title: "重要父任务", tags: [first])
        let child = PlanItem(title: "子任务", tags: [second], localParentID: parent.id)
        let request = PlanRequest(version: UUID(), restricted: false, filter: .init(), omniEnabled: false,
            projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(), zone: .current,
            today: PlanPolicy.calendar.startOfDay(for: .now), timeline: false, backlog: .unscheduled)
        let input = PlanQuadrantPage.Input(request: request, config: config, query: "", railQuery: "")
        let page = try PlanQuadrantPage(input: input, items: [parent, child], preferences: .init(),
                                        catalog: nil, dependencies: [], pending: false)
        let row = try #require(page.cards[.q2]?.sections.first?.rows.first)
        #expect(page.parentCaption(for: row, source: .q2)?.contains("I 象限") == true)
    }
}
