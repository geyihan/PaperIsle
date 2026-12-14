import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划中心客户文件夹与日历报告")
struct PlanCustomerScopeTests {
    private enum Sample {
        static let monday = "2026-12-14"
        static let branch = OmniCatalog.Folder(id: "scopeA", name: "书展", parentID: nil)
        static let nested = OmniCatalog.Folder(id: "partA", name: "会场", parentID: branch.id)
        static let other = OmniCatalog.Folder(id: "scopeB", name: branch.name, parentID: nil)
        static let empty = OmniCatalog.Folder(id: "empty", name: "备选", parentID: nil)
        static let project = OmniCatalog.Project(id: "projA", name: "筹备", folderID: branch.id)
        static let event = OmniCatalog.Project(id: "event", name: "安排", folderID: nested.id)
        static let sibling = OmniCatalog.Project(id: "projB", name: project.name, folderID: other.id)
        static let primary = PlanFacet(id: project.id, path: [branch.name, project.name])
        static let secondary = PlanFacet(id: event.id, path: [branch.name, nested.name, event.name])
        static let foreign = PlanFacet(id: sibling.id, path: primary.path)
        static let tag = PlanFacet(id: "focus", path: ["重点"])
        static let next = PlanFacet(id: "later", path: ["跟进"])
        static let secret = PlanFacet(id: "excluded", path: ["外部分类"])
        static let folder = OmniCustomerScope(folderID: branch.id)
        static let parent = "parent", child = "child", sub = "sub"

        static func task(_ id: String, _ project: PlanFacet?, _ day: Date?, _ tags: [PlanFacet] = [],
                         status: PlanStatus = .todo) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, status: status, planned: day,
                     completed: status == .done ? day : nil, project: project, tags: tags, remoteID: id)
        }

        static func catalog(_ tasks: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
            OmniCatalog(folders: [branch, nested, other, empty], projects: [project, event, sibling],
                        taskIDs: tasks.filter { !$0.missing }.compactMap(\.remoteID), parents: parents,
                        tags: [tag, next, secret], plannedDates: [:], displayOnly: [])
        }
    }

    private typealias S = Sample

    @Test("客户标识先于日期、分组与统计生效，同名路径及本地同名分类互不混入")
    func scopeBeforeGrouping() throws {
        let day = try WeekPolicy.decode(S.monday)
        let root = S.task(S.parent, S.primary, day, [S.tag, S.next])
        let nested = S.task(S.sub, S.secondary, day, [S.next], status: .done)
        let cancelled = S.task("cancelled", S.primary, day, status: .cancelled)
        var missing = S.task("missing", S.primary, day, [S.secret])
        missing.missing = true
        let items = [root, nested, cancelled, missing, S.task("other", S.foreign, day, [S.secret]),
                     S.task("inbox", nil, day), S.task("outside", S.foreign, day, status: .cancelled),
                     PlanItem(title: "本机", planned: day, project: S.primary, tags: [S.secret])]
        let catalog = S.catalog(items)
        var filter = PlanFilter(focus: day, customer: S.folder)
        for group in PlanGroup.allCases {
            let page = try PlanProjection.make(items: items, preferences: .init(group: group),
                                               filter: filter, catalog: catalog)
            #expect(page.count == 2 && page.hiddenCancelled == 1)
            #expect(page.stats.total == 2 && page.stats.finished == 1 && page.stats.missing == 0)
            #expect(Set(page.rows.map(\.id)) == [root.id, nested.id])
            #expect(Set(page.tree.tags.map(\.id)) == [S.tag.id, S.next.id])
            if group == .project {
                #expect(Set(page.chooserBuckets.map(\.id)) == [S.primary.id, S.secondary.id])
            }
        }
        filter.selected = [S.tag.id, S.next.id]
        let union = try PlanProjection.make(items: items, preferences: .init(), filter: filter, catalog: catalog)
        #expect(union.rows.count == 2 && union.hiddenCancelled == 0)
        filter.selected = [S.foreign.id]
        let excluded = try PlanProjection.make(items: items, preferences: .init(group: .project),
                                                filter: filter, catalog: catalog)
        #expect(excluded.selected == filter.selected && excluded.rows.isEmpty)
        #expect(excluded.buckets.first { $0.id == S.foreign.id }?.label == PlanGroup.project.unavailable)
        filter.scope = .review
        filter.selected = [S.primary.id, S.secondary.id]
        let review = try PlanProjection.make(items: items, preferences: .init(group: .project),
                                             filter: filter, catalog: catalog)
        #expect(review.stats.total == 2 && review.stats.cancelled == 1 && review.hiddenCancelled == 0)
        #expect(Set(review.rows.map(\.id)) == [root.id, nested.id, cancelled.id])
    }

    @Test("筛选跟随子任务时保留真实排期，不借已隐藏的上级扩大可见范围")
    func hierarchyInScope() throws {
        let day = try WeekPolicy.decode(S.monday)
        let tasks = [S.task(S.parent, S.primary, day, [S.tag]), S.task(S.child, S.primary, nil, [S.tag]),
                     S.task(S.sub, S.primary, nil, [S.next]), S.task("pending", S.primary, nil, [S.next]),
                     S.task("other", S.foreign, nil, [S.next])]
        let catalog = S.catalog(tasks, parents: [S.child: S.parent, S.sub: S.child])
        var filter = PlanFilter(focus: day, customer: .init(folderID: S.branch.id, tagID: S.tag.id))
        let page = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter, catalog: catalog)
        let rows = page.days.flatMap(\.outline.rows)
        #expect(rows.map(\.item.title) == [S.parent, S.child])
        #expect(rows.last?.isContext == true && rows.last?.schedule?.day == day)
        #expect(page.stats.total == 1 && page.rows.count == 1)
        filter.scope = .unscheduled
        filter.customer?.tagID = S.next.id
        let queue = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter, catalog: catalog)
        #expect(queue.rows.map(\.title) == ["pending"])
    }

    @Test("报告标明完整客户范围，同名文件夹不能复用另一份预览")
    func scopedReport() throws {
        let day = try WeekPolicy.decode(S.monday)
        var included = S.task(S.child, S.primary, day, [S.tag])
        included.title = "核对会场"
        let tasks = [included, S.task("outside", S.foreign, day, [S.tag]), S.task("otherTag", S.primary, day)]
        let catalog = S.catalog(tasks)
        let scope = OmniCustomerScope(folderID: S.branch.id, projectID: S.project.id, tagID: S.tag.id)
        var filter = PlanFilter(focus: day, customer: scope)
        let page = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter, catalog: catalog)
        let report = try PlanReport.make(page: page, filter: filter, group: .tag)
        let label = try #require(page.customerLabel)
        #expect(label.contains(S.branch.name) && label.contains(S.project.name) && label.contains(S.tag.name))
        #expect(report.body.contains(label) && report.body.contains(PlanOrigin.omniFocus.label))
        #expect(report.body.contains(included.title))
        #expect(!report.filename.contains(S.branch.name))
        for term in [S.branch.id, S.project.id, S.tag.id, S.child, "outside", "otherTag"] {
            #expect(!report.markdown.contains(term))
        }
        filter.customer = .init(folderID: S.other.id)
        #expect(throws: Problem.self) { try PlanReport.make(page: page, filter: filter, group: .tag) }
        filter.customer = nil
        #expect(throws: Problem.self) { try PlanReport.make(page: page, filter: filter, group: .tag) }
    }

    @Test("空文件夹保留空结果，失效目录、跨目录项目、来源冲突与快照不一致均拒绝")
    func unavailableCustomer() throws {
        let day = try WeekPolicy.decode(S.monday)
        let tasks = [S.task(S.parent, S.primary, day)]
        let catalog = S.catalog(tasks)
        var filter = PlanFilter(scope: .month, focus: day, customer: .init(folderID: S.empty.id))
        let empty = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter, catalog: catalog)
        #expect(empty.rows.isEmpty && empty.chooserBuckets.isEmpty && empty.customerLabel != nil)
        for scope in [OmniCustomerScope(folderID: "removed"), .init(folderID: S.branch.id, projectID: S.sibling.id),
                      .init(folderID: S.branch.id, tagID: "removed"), .init(folderID: "")] {
            filter.customer = scope
            #expect(throws: Problem.self) {
                try PlanProjection.make(items: tasks, preferences: .init(), filter: filter, catalog: catalog)
            }
        }
        filter.customer = S.folder
        #expect(throws: Problem.self) { try PlanProjection.make(items: tasks, preferences: .init(), filter: filter) }
        #expect(throws: Problem.self) {
            try PlanProjection.make(items: tasks, preferences: .init(), filter: filter, catalog: S.catalog([]))
        }
        filter.source = .local
        #expect(throws: Problem.self) {
            try PlanProjection.make(items: tasks, preferences: .init(), filter: filter, catalog: catalog)
        }
    }
}
