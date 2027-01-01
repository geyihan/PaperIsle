import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("日历清单与四象限的排序边界")
struct PlannerScopeSortTests {
    private enum F {
        static let day = "2026-12-28"
        static let early = PlanClock(hour: 9, minute: .zero), late = PlanClock(hour: 16, minute: .zero)
        static let small = 15, large = 90
        static let root = "group", first = "alpha", later = "zulu", other = "bravo", peer = "charlie"
        static let project = "Project B", second = "Project A", heading = "备课", tag = "今日优先"
        static let rootDepth = Int.zero, childDepth = 1
    }

    private let day: Date
    private let next: Date
    private let project: PlanFacet
    private let second: PlanFacet
    private let tag: PlanFacet

    init() throws {
        day = try WeekPolicy.decode(F.day)
        next = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: day)).end
        project = try .local(F.project)
        second = try .local(F.second)
        tag = try .local(F.tag)
    }

    private func request(_ sort: TaskBoardSortPreset, scope: PlanScope = .day,
                         timeline: Bool = false, remote: Bool = false) -> PlanRequest {
        PlanRequest(version: UUID(), restricted: false, filter: .init(scope: scope, focus: day),
                    omniEnabled: remote, projectDisplay: .automatic, calendarEnabled: false,
                    calendarRevision: UUID(), zone: .current, today: day, timeline: timeline,
                    backlog: .unscheduled, sort: sort)
    }

    private func calendar(_ items: [PlanItem], _ input: PlanRequest,
                          catalog: OmniCatalog? = nil) throws -> PlanCalendarSnapshot {
        try PlanCalendarSnapshot(request: input, items: items, preferences: .init(), libraries: [:],
                                 catalog: catalog, dependencies: [], calendar: .init(status: .off), now: day)
    }

    private func quadrant(_ items: [PlanItem], _ sort: TaskBoardSortPreset, mode: PlanQuadrantGroupMode = .flat,
                          preferences: PlanPreferences = .init(), previous: PlanQuadrantPage? = nil,
                          rail: String = "", catalog: OmniCatalog? = nil) throws -> PlanQuadrantPage {
        let config = PlanQuadrantConfig(tagIDs: [.q1: tag.id], groupMode: mode, horizon: .allActive)
        let key = previous?.input.request ?? request(.manual, remote: catalog != nil)
        let input = PlanQuadrantPage.Input(request: key, config: config, query: "", railQuery: rail, sort: sort)
        return try PlanQuadrantPage(input: input, items: items, preferences: preferences, catalog: catalog,
                                    dependencies: [], pending: false, previous: previous)
    }

    @Test("日、周和未排期列表按同级估时排序，父子、键盘与统计一致", arguments: [PlanScope.day, .week, .unscheduled])
    func hierarchy(_ scope: PlanScope) throws {
        let date = scope == .unscheduled ? nil : day
        let root = PlanItem(title: F.root, planned: date, estimatedMinutes: F.large)
        let a = PlanItem(title: F.first, planned: date, localParentID: root.id, estimatedMinutes: F.large)
        let b = PlanItem(title: F.later, planned: date, localParentID: root.id, estimatedMinutes: F.small)
        let other = PlanItem(title: F.other, planned: date, estimatedMinutes: F.small)
        let items = [a, root, other, b]
        let original = try calendar(items, request(.manual, scope: scope))
        let sorted = try calendar(items, request(.estimate, scope: scope))
        let visible = try #require(sorted.visibleDays.first(where: { !$0.items.isEmpty }))
        let expected = [other, root, b, a]
        #expect(visible.items == expected)
        #expect(visible.outline.rows.map(\.item) == expected)
        #expect(visible.outline.rows.map(\.depth) == [F.rootDepth, F.rootDepth, F.childDepth, F.childDepth])
        #expect(visible.outline.visible(collapsed: [root.id]).map(\.item) == [other, root])
        #expect(sorted.keyboardRows(timelineIDs: []) == expected)
        #expect(sorted.visibleRows == expected)
        #expect(sorted.projection.rows == original.projection.rows)
        #expect(sorted.projection.stats == original.projection.stats)
        #expect(sorted.projection.dayCapacities == original.projection.dayCapacities)
    }

    @Test("继承排期的说明行保持父子层级，不加入统计和键盘目标")
    func inheritedContext() throws {
        let root = PlanItem(title: F.root, origin: .omniFocus, planned: day, remoteID: F.root)
        let context = PlanItem(title: F.later, origin: .omniFocus, remoteID: F.later)
        let child = PlanItem(title: F.first, origin: .omniFocus, planned: day, remoteID: F.first)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [F.root, F.later, F.first],
                                  parents: [F.later: F.root, F.first: F.later])
        let page = try calendar([child, root, context], request(.title, remote: true), catalog: catalog)
        let rows = try #require(page.visibleDays.first?.outline.rows)
        #expect(rows.map(\.item) == [root, context, child])
        #expect(rows.map(\.isContext) == [false, true, false])
        #expect(page.visibleRows == [root, child])
        #expect(page.keyboardRows(timelineIDs: []) == page.visibleRows)
        #expect(page.projection.stats.total == page.visibleRows.count)
    }

    @Test("分段排期使用当前日的首段时刻，时间轴不跟随清单排序")
    func assignedPart() throws {
        var parts = PlanItem(title: F.first, estimatedMinutes: F.large)
        try parts.setScheduleParts([
            .init(day: day, clock: F.early, minutes: F.small),
            .init(day: next, clock: F.late, minutes: F.small)
        ])
        let peer = PlanItem(title: F.later, planned: next, plannedClock: F.early)
        let items = [parts, peer]
        let list = try calendar(items, request(.planned, scope: .week))
        #expect(list.visibleDays.first(where: { $0.date == next })?.items == [peer, parts])
        #expect(list.visibleRows == items)
        let grid = try calendar(items, request(.planned, scope: .week, timeline: true))
        let standard = try calendar(items, request(.manual, scope: .week, timeline: true))
        #expect(grid.visibleDays.map(\.items) == standard.visibleDays.map(\.items))
        #expect(grid.timeline[next]?.timedBlocks == standard.timeline[next]?.timedBlocks)
    }

    @Test("切换排序只重建卡片顺序，未分级检索、原始行定位和折叠不串位")
    func quadrantCache() throws {
        let root = PlanItem(title: F.root, tags: [tag])
        let later = PlanItem(title: F.later, tags: [tag], localParentID: root.id)
        let first = PlanItem(title: F.first, tags: [tag], localParentID: root.id)
        let matching = PlanItem(title: F.first)
        let free = [PlanItem(title: F.later), matching]
        let items = [root, later, first] + free
        let initial = try quadrant(items, .manual)
        let sorted = try quadrant(items, .title, previous: initial)
        let group = try #require(sorted.cards[.q1]?.sections.first)
        #expect(initial.cards[.q1]?.sections.first?.rows.map(\.item) == [root, later, first])
        #expect(group.rows.map(\.item) == [root, first, later])
        #expect(group.visibleRows(folded: [root.id]).map(\.item) == [root])
        #expect(sorted.rail.sections.first?.rows.map(\.item) == Array(free.reversed()))
        #expect(sorted.grades == initial.grades && sorted.rows == initial.rows)
        for item in items { #expect(sorted.row(for: item.id)?.item == item) }
        let filtered = try quadrant(items, .title, previous: sorted, rail: F.first)
        #expect(filtered.rail.sections.first?.rows.map(\.item) == [matching])
        let restored = try quadrant(items, .manual, previous: filtered)
        #expect(restored.cards[.q1]?.sections.first?.rows.map(\.item) == [root, later, first])
    }

    @Test("项目排序保留分节次序，范围外的项目不会因排序出现")
    func headings() throws {
        let a = PlanItem(title: F.first, project: project, tags: [tag])
        let b = PlanItem(title: F.later, project: project, tags: [tag])
        let other = PlanItem(title: F.other, project: second, tags: [tag])
        let sections = try ProjectHeadings().applying(.create(F.heading, member: b.reviewIdentity), in: project.id)
        var prefs = PlanPreferences(projectHeadings: sections)
        let items = [a, b, other]
        let page = try quadrant(items, .project, mode: .project, preferences: prefs)
        #expect(page.cards[.q1]?.sections.flatMap { $0.rows.map(\.item) } == [other, b, a])
        prefs.workScope = .init(excludedProjects: [second.id])
        let input = try quadrant(items, .project, mode: .project, preferences: prefs)
        #expect(input.cards[.q1]?.sections.flatMap { $0.rows.map(\.item) } == [b, a])
        #expect(input.row(for: other.id) == nil)
    }

    @Test("同步时刻与估时参与排序，本机调整优先，未知估时始终置后")
    func remote() throws {
        var remote = ActionFixture.item(F.later)
        remote.planned = day
        remote.remotePlan = day
        let peer = PlanItem(title: F.first, planned: day, plannedClock: F.late, estimatedMinutes: F.large)
        let unknown = PlanItem(title: F.other, planned: day)
        var catalog = ActionFixture.catalog([remote])
        catalog.plannedDates = [F.later: try #require(F.early.exactDate(on: day))]
        catalog.taskMeta?[F.later] = .init(estimatedMinutes: F.small)
        let planned = try calendar([peer, remote], request(.planned, remote: true), catalog: catalog)
        #expect(planned.visibleRows == [remote, peer])
        let short = try quadrant([peer, unknown, remote], .estimate, catalog: catalog)
        #expect(short.rail.sections.first?.rows.map(\.item) == [remote, peer, unknown])
        let long = try quadrant([peer, unknown, remote], .longest, previous: short, catalog: catalog)
        #expect(long.rail.sections.first?.rows.map(\.item) == [peer, remote, unknown])
        remote.plannedClock = F.late
        let adjusted = try calendar([peer, remote], request(.planned, remote: true), catalog: catalog)
        #expect(adjusted.visibleRows == [peer, remote])
    }

    @Test("截止日采用上级生效期限，隐藏上级不会额外生成任务")
    func effectiveDue() throws {
        let root = PlanItem(title: F.root, due: day)
        let child = PlanItem(title: F.later, planned: day, tags: [tag], localParentID: root.id)
        let peer = PlanItem(title: F.first, planned: day, due: next, tags: [tag])
        let items = [peer, child, root]
        let snapshot = try calendar(items, request(.deadline))
        #expect(snapshot.visibleRows == [child, peer])
        let page = try quadrant(items, .deadline)
        #expect(page.cards[.q1]?.sections.first?.rows.map(\.item) == [child, peer])
        #expect(page.row(for: child.id)?.effectiveDue == day)
    }
}
