import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作负荷和周统计明细的任务层级")
struct PlannerDetailHierarchyTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let parent = "课程", child = "编写例题", sibling = "复核答案"
        static let remoteParent = "root", remoteChild = "lesson"
        static let tag = PlanFacet(id: "review", path: ["校对"])
        static let one = 1
    }

    private let monday: Date
    init() throws { monday = try WeekPolicy.decode(Sample.monday) }

    @Test("首要风险分区不混排，日期搜索结果只补标题，不增加可操作行")
    func priorities() throws {
        let due = monday.addingTimeInterval(-OmniTodayIndex.afterDeadline)
        let parent = PlanItem(title: Sample.parent)
        let child = PlanItem(title: Sample.child, due: due, localParentID: parent.id)
        let sibling = PlanItem(title: Sample.sibling, planned: monday, localParentID: parent.id)
        let tasks = [sibling, parent, child]
        let scope = try WorkloadScope(items: tasks, catalog: nil, preferences: .init(), filter: .init())
        let page = try WorkloadAnalysis(scope: scope, now: monday, capacity: WorkloadPolicy.defaultCapacity)
        let sections = page.sections(for: page.rows)
        #expect(sections.map(\.id) == [.overdue, nil])
        #expect(sections.flatMap(\.rows).map(\.id) == [child.id, sibling.id, parent.id])
        #expect(page.atRisk == Sample.one && page.rows.count == tasks.count)
        let first = try #require(sections.first)
        let overdue = try page.hierarchy.outline(for: first.rows.map(\.task.item))
        #expect(overdue.rows.compactMap(\.title) == [parent.title])
        #expect(overdue.rows.last?.id == child.id)
        let last = try #require(sections.last)
        let plain = try page.hierarchy.outline(for: last.rows.map(\.task.item))
        #expect(plain.rows.map(\.id) == [parent.id, sibling.id])
        #expect(plain.rows.compactMap(\.title).isEmpty)
        let search = try page.results(day: monday, query: Sample.sibling)
        #expect(search.map(\.id) == [sibling.id])
        let filtered = try page.hierarchy.outline(for: search.map(\.task.item))
        #expect(filtered.rows.compactMap(\.title) == [parent.title])
        #expect(filtered.visible(collapsed: [parent.id]).map(\.id) == [parent.id])
    }

    @Test("工作负荷标签外的上级仍可传递计划日期，但不泄露上级标题")
    func scope() throws {
        let parent = PlanItem(title: Sample.parent, origin: .omniFocus, planned: monday,
                              remoteID: Sample.remoteParent, remotePlan: monday)
        let child = PlanItem(title: Sample.child, origin: .omniFocus, tags: [Sample.tag],
                             remoteID: Sample.remoteChild)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Sample.remoteParent, Sample.remoteChild],
                                  parents: [Sample.remoteChild: Sample.remoteParent], tags: [Sample.tag],
                                  plannedDates: [Sample.remoteParent: monday], displayOnly: [])
        let scope = try WorkloadScope(items: [child, parent], catalog: catalog, preferences: .init(group: .tag),
                                      filter: .init(selected: [Sample.tag.id]))
        let page = try WorkloadAnalysis(scope: scope, now: monday, capacity: WorkloadPolicy.defaultCapacity)
        #expect(page.days.first?.planned == Sample.one)
        #expect(page.rows.map(\.id) == [child.id])
        #expect(page.hierarchy.parentTitle(of: child.id) == nil)
        #expect(page.rows.first?.task.schedule?.inherited == true)
    }

    @Test("周统计明细不沿用当前卡片筛选，不跨周恢复父任务")
    func weeklyBreakdown() throws {
        let next = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
        let outside = PlanItem(title: Sample.parent, planned: next)
        let parent = PlanItem(title: Sample.parent, planned: monday, localParentID: outside.id)
        let child = PlanItem(title: Sample.child, status: .doing, planned: monday, localParentID: parent.id)
        let request = PlanRequest(version: UUID(), restricted: false, filter: .init(scope: .week, focus: monday),
                                  omniEnabled: false, projectDisplay: .automatic, calendarEnabled: false,
                                  calendarRevision: UUID(), zone: .current, today: monday, timeline: false,
                                  backlog: .unscheduled, weekBreakdown: .finished)
        let snapshot = try PlanCalendarSnapshot(request: request, items: [child, parent, outside], preferences: .init(),
                                                libraries: [:], catalog: nil, dependencies: [],
                                                calendar: .init(status: .off), now: monday)
        #expect(snapshot.visibleRows.isEmpty)
        #expect(snapshot.weekDetailHierarchy.parentTitle(of: parent.id) == nil)
        let running = snapshot.projection.rows.filter {
            WeekPlanBreakdown.running.matches($0, today: monday, runningIDs: snapshot.projection.runningIDs)
        }
        #expect(running == [child])
        let outline = try snapshot.weekDetailHierarchy.outline(for: running)
        #expect(outline.rows.map(\.id) == [parent.id, child.id])
        #expect(outline.rows.compactMap(\.title) == [parent.title])
        #expect(outline.rows.first?.count == Sample.one)
    }
}
