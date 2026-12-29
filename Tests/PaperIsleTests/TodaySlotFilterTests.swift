import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("今日空档的候选可见范围")
struct TodaySlotFilterTests {
    private typealias Index = OmniTodayIndex
    private enum F {
        static let project = "学习", tag = "练习", group = "课程大纲", work = "整理资料", study = "预习"
        static let remote = "external", parent = "series", child = "chapter", missing = "unknown"
        static let one = 1, invalidQuery = "首行\n次行"
        static let day = PlanPolicy.calendar.startOfDay(for: ActionFixture.now)
        static let clock = PlanCapacitySettings().workdayStart
        static let eastern = "Pacific/Kiritimati", western = "Pacific/Pago_Pago"
    }

    private func personal(_ items: [PlanItem], preferences: PlanPreferences = .init(),
                          catalog: OmniCatalog? = nil, enabled: Bool = false, origin: PlanOrigin? = nil) throws
    -> Index.Personal {
        try Index.Personal(items: items, catalog: catalog, enabled: enabled, preferences: preferences, origin: origin)
    }

    @Test("未排期任务不要求已在今日分组中，父任务、项目、标签与搜索条件取交集")
    func filters() throws {
        let project = try PlanFacet.local(F.project)
        let tag = try PlanFacet.local(F.tag)
        let parent = PlanItem(title: F.group, project: project, tags: [tag])
        let child = PlanItem(title: F.study, project: project, tags: [tag], localParentID: parent.id)
        let other = PlanItem(title: F.study, project: project)
        let inbox = PlanItem(title: F.work)
        let index = try personal([parent, child, other, inbox])
        let selection = Index.Filter(query: F.group, project: .project(project.id), tag: .tag(tag.id))
        #expect(try index.page(now: ActionFixture.now, filter: selection).pending == .zero)
        #expect(try index.schedulingItems(filter: selection) == [child])
        #expect(try index.schedulingItems(filter: .init(query: F.project)) == [child, other])
        #expect(try index.schedulingItems(filter: .init(query: F.tag)) == [child])
        #expect(try index.schedulingItems(filter: .init(project: .inbox, tag: .untagged)) == [inbox])
        #expect(try index.schedulingItems(filter: .init(query: F.group, tag: .untagged)).isEmpty)
    }

    @Test("不能通过空档恢复被排除的项目或关闭的来源")
    func sourcesAndScope() throws {
        let project = try PlanFacet.local(F.project)
        let local = PlanItem(title: F.study, project: project)
        let markdown = PlanItem(title: F.work, origin: .markdown,
                                key: .init(library: UUID(), document: UUID()),
                                markdown: .init(line: F.one, text: F.work, heading: nil))
        let remote = ActionFixture.item(F.remote)
        let items = [local, markdown, remote]
        let catalog = ActionFixture.catalog(items)
        var preferences = PlanPreferences()
        preferences.workScope.excludedProjects = [project.id]
        let offline = try personal(items, preferences: preferences, catalog: catalog)
        #expect(try offline.schedulingItems() == [markdown])
        #expect(throws: Problem.self) {
            try offline.schedulingItems(filter: .init(project: .project(project.id)))
        }
        let all = try personal(items, catalog: catalog, enabled: true)
        #expect(try all.schedulingItems() == items)
        let targeted = try personal(items, catalog: catalog, enabled: true, origin: .markdown)
        #expect(try targeted.schedulingItems() == [markdown])
        let disabled = try personal(items, catalog: catalog, origin: .omniFocus)
        #expect(try disabled.schedulingItems().isEmpty)
    }

    @Test("旅行后按分段原民用日期归入今日，不套用异地时钟")
    func civilDay() throws {
        let local = PlanPolicy.calendar
        var source = local
        let east = try #require(TimeZone(identifier: F.eastern))
        let west = try #require(TimeZone(identifier: F.western))
        source.timeZone = local.timeZone.secondsFromGMT(for: F.day) < east.secondsFromGMT(for: F.day) ? east : west
        var item = PlanItem(title: F.study, estimatedMinutes: PlanClock.minutesPerHour)
        try item.setScheduleParts([.init(day: F.day, clock: F.clock, minutes: PlanCapacitySettings.defaultBlock)],
                                  calendar: source)
        let part = try #require(item.scheduleParts?.first)
        let displayed = try #require(part.displayDay(in: local))
        #expect(displayed != local.startOfDay(for: part.day))
        let index = try personal([item])
        let page = try index.page(now: displayed)
        let row = try #require(page.rows(in: .planned).first)
        #expect(row.planned == displayed && row.plannedTime == nil)
        #expect(try index.page(now: part.day).group(containing: item.id) != .planned)
    }

    @Test("失效选择、客户范围、非法搜索不能退回全量候选")
    func invalidFilters() throws {
        let index = try personal([PlanItem(title: F.work)])
        let longQuery = String(repeating: F.study, count: PlannerLayout.filterLimit + F.one)
        let filters: [Index.Filter] = [
            .init(tag: .tag(F.missing)), .init(project: .project(F.missing)),
            .init(folderID: F.missing), .init(sources: .all),
            .init(query: F.invalidQuery), .init(query: longQuery)
        ]
        for filter in filters {
            #expect(throws: Problem.self) { try index.schedulingItems(filter: filter) }
        }
    }

    @Test("继承排期、整项固定、取消和完成任务不入选，已有固定段只返回一个原任务")
    func reservations() throws {
        var parent = ActionFixture.item(F.parent)
        parent.planned = F.day
        let child = ActionFixture.item(F.child)
        let catalog = ActionFixture.catalog([parent, child], parents: [F.child: F.parent])
        let fixed = PlanItem(title: F.study, planned: F.day, schedulePinned: true)
        let cancelled = PlanItem(title: F.study, status: .cancelled)
        let done = PlanItem(title: F.work, status: .done, completed: F.day)
        var partial = PlanItem(title: F.study, estimatedMinutes: PlanClock.minutesPerHour)
        try partial.setScheduleParts([.init(day: F.day, clock: F.clock,
                                             minutes: PlanCapacitySettings.defaultBlock, schedulePinned: true)])
        let items = [parent, child, fixed, cancelled, done, partial]
        let index = try personal(items, catalog: catalog, enabled: true)
        #expect(try index.schedulingItems() == [partial])
    }
}
