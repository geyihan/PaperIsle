import Foundation
import Testing
@testable import PaperIsle

@Suite("甘特图可见行和标记")
struct GanttListingTests {
    let day: Date
    let period: GanttPeriod

    init() throws {
        day = try WeekPolicy.decode("2026-12-14")
        period = try GanttPeriod(focus: day, zoom: .day, now: day)
    }

    private func projection(_ items: [PlanItem], catalog: OmniCatalog? = nil) throws -> GanttProjection {
        try GanttProjection.make(items: items, catalog: catalog, preferences: .init(), filter: .init(focus: day),
                                 interval: period.interval, now: day)
    }

    @Test("多级折叠不吞掉同级任务，项目计数、进度和范围保持不变")
    func folding() throws {
        let ids = ["parent", "middle", "child", "sibling", "other"]
        let items = ids.map { PlanItem(title: $0, origin: .omniFocus, planned: day, remoteID: $0) }
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: ids,
                                  parents: ["middle": "parent", "child": "middle", "sibling": "parent"],
                                  tags: [], plannedDates: [:], displayOnly: [])
        let source = try projection(items, catalog: catalog)
        let project = try #require(source.projects.first)
        var selection = GanttSelection(collapsed: [items[1].id])
        func visible() throws -> [String] {
            let listing = try GanttListing(period: period, projection: source, selection: selection)
            #expect(listing.buckets.first?.count == items.count)
            guard case .project(let group, _) = listing.lines.first else {
                Issue.record("未展示项目")
                return []
            }
            #expect(group.total == 3 && group.summaryStart == day && group.summaryEnd == day)
            return listing.lines.compactMap { line in
                guard case .task(let row, _) = line else { return nil }
                return row.item.title
            }
        }
        #expect(try visible() == ["parent", "middle", "sibling", "other"])
        selection.collapsed.insert(items[0].id)
        #expect(try visible() == ["parent", "other"])
        selection.folded.insert(project.id)
        #expect(try visible().isEmpty)
        selection = GanttSelection()
        #expect(try visible() == ids)
    }

    @Test("项目多选只影响图中行，过期选择保留空结果，清除后恢复")
    func selection() throws {
        let items = try ["活动", "印刷"].map { PlanItem(title: $0, project: try .local($0)) }
        let source = try projection(items)
        let first = try #require(source.projects.first)
        func listing(_ ids: Set<String>) throws -> GanttListing {
            try GanttListing(period: period, projection: source, selection: .init(projects: ids))
        }
        let one = try listing([first.id])
        #expect(one.lines.count == 2 && one.buckets.count == items.count)
        #expect(try listing(["missing"]).lines.isEmpty)
        #expect(try listing([]).lines.count == 4)
        #expect(try listing(Set(source.projects.map(\.id))).lines.count == 4)
    }

    @Test("新建子任务只展开所属项目和祖先，保留其他折叠与项目选择")
    func revealChild() throws {
        let ids = ["parent", "middle", "child", "other", "sibling"]
        let items = ids.map { PlanItem(title: $0, origin: .omniFocus, planned: day, remoteID: $0) }
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: ids,
                                  parents: ["middle": "parent", "child": "middle", "sibling": "other"],
                                  tags: [], plannedDates: [:], displayOnly: [])
        let local = PlanItem(title: "本地", planned: day)
        let source = try projection(items + [local], catalog: catalog)
        let inbox = GanttProjection.unassignedKey(for: .omniFocus)
        let unassigned = GanttProjection.unassignedKey(for: .local)
        #expect(inbox != unassigned)
        #expect(unassigned == GanttProjection.unassignedKey(for: .markdown))
        let selection = GanttSelection(projects: [inbox], folded: [inbox, unassigned],
                                       collapsed: [items[0].id, items[1].id, items[3].id])
        let listing = try GanttListing(period: period, projection: source, selection: selection)
        #expect(try listing.locate(local.id, in: source, selection: selection) == .outside)
        let expanded = GanttSelection(projects: [inbox], folded: [unassigned], collapsed: [items[3].id])
        #expect(try listing.locate(items[2].id, in: source, selection: selection) == .expand(expanded))
        let visible = try GanttListing(period: period, projection: source, selection: expanded)
        #expect(try visible.locate(items[2].id, in: source, selection: expanded) == .visible(3))
    }

    @Test("新建任务定位不绕过当前时段、来源和项目筛选")
    func revealFiltered() throws {
        let selected = try PlanFacet.local("活动"), hidden = try PlanFacet.local("印刷")
        let current = PlanItem(title: "准备", planned: day, project: selected)
        let outside = PlanItem(title: "下期", planned: period.interval.end, project: selected)
        let other = PlanItem(title: "打样", planned: day, project: hidden)
        let source = try projection([current, outside, other])
        let selection = GanttSelection(projects: [selected.id], folded: [hidden.id])
        let listing = try GanttListing(period: period, projection: source, selection: selection)
        #expect(try listing.locate(outside.id, in: source, selection: selection) == .outside)
        #expect(try listing.locate(other.id, in: source, selection: selection) == .outside)
        let restricted = try GanttProjection.make(items: [current], catalog: nil, preferences: .init(),
                                                  filter: .init(focus: day, source: .omniFocus),
                                                  interval: period.interval, now: day)
        let filtered = try GanttListing(period: period, projection: restricted, selection: selection)
        #expect(try filtered.locate(current.id, in: restricted, selection: selection) == .outside)
    }

    @Test("三种同日标记垂直分开，月刻度边缘不裁切")
    func collision() throws {
        let month = try GanttPeriod(focus: day, zoom: .month, now: day)
        let size = CGSize(width: PlannerLayout.min.width - GanttUI.labelMin, height: GanttUI.row)
        for date in [month.interval.start, month.interval.end.addingTimeInterval(-1)] {
            let plot = GanttPlot(period: month, size: size, planned: date, deadline: date, completed: date)
            let plan = try #require(plot.plan), due = try #require(plot.due), done = try #require(plot.done)
            #expect(plot.window != nil)
            #expect(plan.x == due.x && due.x == done.x)
            #expect(plan.y < due.y && due.y < done.y)
            #expect(plan.x >= GanttUI.markerPad && done.x <= size.width - GanttUI.markerPad)
            #expect(plan.y > .zero && done.y < size.height)
        }
    }

    @Test("空尺寸、无日期、单点与反向日期都不产生虚假工期")
    func markers() throws {
        let size = CGSize(width: PlannerLayout.min.width, height: GanttUI.row)
        let invalid = GanttPlot(period: period, size: .zero, planned: day, deadline: day, completed: day)
        #expect(invalid.plan == nil && invalid.due == nil && invalid.done == nil && invalid.window == nil)
        let due = GanttPlot(period: period, size: size, planned: nil, deadline: day, completed: nil)
        #expect(due.window == nil && due.plan == nil && due.due != nil && due.done == nil)
        let reversed = GanttPlot(period: period, size: size, planned: period.interval.end, deadline: day, completed: nil)
        #expect(reversed.window == nil && reversed.plan == nil && reversed.due != nil)
        let empty = GanttPlot(period: period, size: size, planned: nil, deadline: nil, completed: nil)
        #expect(empty.plan == nil && empty.due == nil && empty.done == nil && empty.window == nil)
        #expect(GanttUI.fraction(.zero, .zero) == PlanCalendarLayout.valueMissing)
    }
}
