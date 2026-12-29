import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划清单的可见层级和跨区标题")
struct PlannerListHierarchyTests {
    private enum Sample {
        static let root = "课程设计", lesson = "设计习题", review = "核对例题", other = "另一课程"
        static let remoteRoot = "module", remoteChild = "module_part"
        static let blank = "  "
        static let one = 1
    }

    @Test("按标识连接同名任务，过滤任一端后均不反查或跳过中间层")
    func restrictedPaths() throws {
        let root = PlanItem(title: Sample.root)
        let lesson = PlanItem(title: Sample.lesson, localParentID: root.id)
        let child = PlanItem(title: Sample.review, localParentID: lesson.id)
        let unrelated = PlanItem(title: Sample.lesson)
        let data = [unrelated, child, root, lesson]
        let hierarchy = try PlannerListHierarchy(items: data, catalog: nil)
        let outline = try hierarchy.outline(for: [child, unrelated])
        #expect(outline.rows.map(\.id) == [root.id, lesson.id, child.id, unrelated.id])
        #expect(outline.visible(collapsed: [root.id]).map(\.id) == [root.id, unrelated.id])
        #expect(outline.ancestors(of: unrelated.id).isEmpty)
        let cut = hierarchy.restricting(to: [root.id, child.id, unrelated.id])
        #expect(cut.parentTitle(of: child.id) == nil)
        #expect(cut.parentTitle(of: lesson.id) == nil)
        #expect(try cut.outline(for: [child]).rows.map(\.id) == [child.id])
        let partial = hierarchy.restricting(to: [lesson.id, child.id])
        #expect(partial.parentTitle(of: child.id) == lesson.title)
        #expect(try partial.outline(for: [child]).rows.compactMap(\.title) == [lesson.title])
        #expect(try PlannerListHierarchy(items: [root, child], catalog: nil).isEmpty)
    }

    @Test("不读取失联、扩展关闭或目录外的上级")
    func inactiveParent() throws {
        let parent = PlanItem(title: Sample.root, origin: .omniFocus, remoteID: Sample.remoteRoot)
        let child = PlanItem(title: Sample.review, origin: .omniFocus, remoteID: Sample.remoteChild)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Sample.remoteRoot, Sample.remoteChild],
                                  parents: [Sample.remoteChild: Sample.remoteRoot])
        let pair = [child, parent]
        #expect(try PlannerListHierarchy(items: pair, catalog: nil).isEmpty)
        #expect(try PlannerListHierarchy(items: [child], catalog: catalog).isEmpty)
        var missing = parent
        missing.missing = true
        #expect(try PlannerListHierarchy(items: [child, missing], catalog: catalog).isEmpty)
        let hierarchy = try PlannerListHierarchy(items: pair, catalog: catalog)
        #expect(hierarchy.parentTitle(of: child.id) == parent.title)
        var clone = parent
        clone.id = UUID()
        #expect(throws: (any Error).self) { try PlannerListHierarchy(items: pair + [clone], catalog: catalog) }
    }

    @Test("跨项目、跨来源、空标题、重复、循环与超限不会变成可操作任务树")
    func invalidLinks() throws {
        let parent = PlanItem(title: Sample.root)
        let child = PlanItem(title: Sample.review, localParentID: parent.id)
        var other = parent
        other.project = try PlanFacet.local(Sample.other)
        var invalid = parent
        invalid.title = Sample.blank
        var remote = parent
        remote.origin = .omniFocus
        for rejected in [[other, child], [remote, child], [invalid, child], [child, child]] {
            #expect(throws: (any Error).self) { try PlannerListHierarchy(items: rejected, catalog: nil) }
        }
        var cycle = parent
        cycle.localParentID = child.id
        #expect(throws: (any Error).self) {
            try PlannerListHierarchy(items: [cycle, child], catalog: nil).outline(for: [child])
        }
        #expect(throws: (any Error).self) {
            try PlannerListHierarchy(items: Array(repeating: parent, count: PlanPolicy.maxItems + Sample.one), catalog: nil)
        }
    }

    @Test("分到不同象限只补可见上级名，未命中的上级和本组父行不再补标题")
    func quadrantCaption() throws {
        let first = try PlanFacet.local(Sample.root), second = try PlanFacet.local(Sample.other)
        let config = PlanQuadrantConfig(tagIDs: [.q1: first.id, .q2: second.id])
        let parent = PlanItem(title: Sample.root, tags: [first])
        let child = PlanItem(title: Sample.lesson, tags: [second], localParentID: parent.id)
        let grandchild = PlanItem(title: Sample.review, localParentID: child.id)
        let request = PlanRequest(version: UUID(), restricted: false, filter: PlanFilter(), omniEnabled: false,
                                  projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(),
                                  zone: .current, today: PlanPolicy.calendar.startOfDay(for: .now),
                                  timeline: false, backlog: .unscheduled)
        func page(query: String = "") throws -> PlanQuadrantPage {
            let input = PlanQuadrantPage.Input(request: request, config: config, query: query, railQuery: "")
            return try PlanQuadrantPage(input: input, items: [grandchild, child, parent], preferences: .init(),
                                        catalog: nil, dependencies: [], pending: false)
        }
        let all = try page()
        let branch = try #require(all.cards[.q2]?.sections.first?.rows)
        #expect(branch.map(\.id) == [child.id, grandchild.id])
        let top = try #require(branch.first), nested = try #require(branch.last)
        #expect(all.parentCaption(for: top) == parent.title)
        #expect(all.parentCaption(for: nested) == nil)
        let filtered = try page(query: child.title)
        let match = try #require(filtered.cards[.q2]?.sections.first?.rows.first)
        #expect(filtered.parentCaption(for: match) == nil)
    }
}
