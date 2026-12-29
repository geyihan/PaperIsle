import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("客户工作台和项目进度中的父子任务")
struct WorkbenchHierarchyTests {
    private enum Sample {
        static let monday = "2026-12-28", one = 1, two = 2
        static let folder = OmniCatalog.Folder(id: "folder", name: "示例客户", parentID: nil)
        static let project = OmniCatalog.Project(id: "project", name: "示例项目", folderID: folder.id)
        static let facet = PlanFacet(id: project.id, path: [folder.name, project.name])
        static let parent = "parent", child = "child", delivery = "delivery", label = "示例标签"

        static func remote(_ id: String, planned: Date? = nil, completed: Date? = nil) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, status: completed == nil ? .todo : .done,
                     planned: planned, completed: completed, project: facet, remoteID: id)
        }
    }
    private typealias S = Sample

    @Test("工作台按原顺序截取预览和搜索结果，补齐父标题不重复计入待办和本周交付")
    func customerWorkbench() throws {
        let now = try WeekPolicy.decode(S.monday)
        let parent = S.remote(S.parent)
        let child = S.remote(S.child, planned: now)
        let delivery = S.remote(S.delivery, completed: now)
        let items = [parent, child, delivery]
        let catalog = OmniCatalog(folders: [S.folder], projects: [S.project], taskIDs: items.compactMap(\.remoteID),
                                  parents: [S.child: S.parent, S.delivery: S.child])
        let index = try OmniProjectIndex(catalog: catalog, items: items, sources: .omni)
        let board = try CustomerWorkbench(index: index, folderID: S.folder.id, now: now)
        #expect(board.pending.map(\.item) == [child, parent])
        let pending = try board.hierarchy.outline(for: board.pending.map(\.item))
        #expect(pending.rows.map(\.id) == [parent.id, child.id])
        #expect(pending.rows.compactMap(\.title).isEmpty)
        #expect(pending.visible(collapsed: [parent.id]).map(\.id) == [parent.id])

        let preview = board.pending.prefix(S.one).map(\.item)
        #expect(try board.results(.pending, query: S.child).map(\.item) == preview)
        let limited = try board.hierarchy.outline(for: preview)
        #expect(limited.rows.compactMap(\.title) == [parent.title])
        #expect(limited.rows.last?.depth == S.one)

        let results = try board.results(.thisWeek, query: S.delivery).map(\.item)
        #expect(board.thisWeek == S.one && results == [delivery])
        let delivered = try board.hierarchy.outline(for: results)
        #expect(delivered.rows.compactMap(\.title) == [parent.title, child.title])
        #expect(delivered.rows.last?.id == delivery.id && delivered.rows.last?.depth == S.two)
    }

    @Test("项目进度保留进行中优先的原任务及完成数，只为可见的上级补标题")
    func projectProgress() throws {
        let now = try WeekPolicy.decode(S.monday)
        let tag = try PlanFacet.local(S.label)
        let done = PlanItem(title: S.delivery, status: .done, completed: now, project: S.facet)
        let parent = PlanItem(title: S.parent, project: S.facet, localParentID: done.id)
        let child = PlanItem(title: S.child, status: .doing, project: S.facet, tags: [tag], localParentID: parent.id)
        let items = [parent, child, done]
        let report = try PlanProjectProgress(items: items, preferences: .init(), filter: .init(focus: now), now: now)
        let row = try #require(report.rows.first)
        #expect(row.finished == S.one && row.count == items.count)
        #expect(row.remaining == [child, parent])
        let outline = try report.hierarchy.outline(for: row.remaining)
        #expect(outline.rows.map(\.id) == [done.id, parent.id, child.id])
        #expect(outline.rows.compactMap(\.title) == [done.title])
        #expect(outline.rows.last?.depth == S.two)

        let filtered = try PlanProjectProgress(items: items, preferences: .init(group: .tag),
                                               filter: .init(focus: now, selected: [tag.id]), now: now)
        let scoped = try #require(filtered.rows.first)
        #expect(scoped.count == S.one && scoped.remaining == [child])
        let only = try filtered.hierarchy.outline(for: scoped.remaining)
        #expect(only.rows.map(\.id) == [child.id])
        #expect(only.rows.first?.depth == .zero)
    }
}
