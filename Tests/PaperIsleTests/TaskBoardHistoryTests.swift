import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct TaskBoardHistoryTests {
    private typealias F = ActionFixture

    private enum Sample {
        static let series = "reading", earlier = "reading.1", recent = "reading.2"
        static let parent = "topic", child = "practice", cleared = "cleared"
        static let oldGroup = "oldGroup", oldLeaf = "oldLeaf"
        static let clock = PlanCapacitySettings().workdayStart
        static let unknown = "unknown", local = "本地学习"
        static let seconds = 17
        static let day = PlanPolicy.calendar.startOfDay(for: F.now)
        static let before = day.addingTimeInterval(-TimeInterval(seconds))
        static let now = day.addingTimeInterval(TimeInterval(seconds))
        static let past = OmniCatalog.CompletionState(repeating: false, past: true, modified: nil)
    }

    private func board(_ scope: TaskBoardScope, on day: Date = Sample.day) throws -> TaskBoardProjection {
        try TaskBoardProjection(scope: scope, state: .init(), period: TaskBoardPeriod(unit: .day, focus: day))
    }

    @Test("已完成项目保留可核对的成果，不带出遗留待办或已放弃的项目")
    func completedProject() throws {
        var finished = F.item(Sample.child)
        finished.status = .done
        finished.completed = Sample.now
        var pending = F.item(Sample.cleared)
        pending.planned = Sample.day
        let rows = [finished, pending]
        func scope(_ status: OmniCatalog.ProjectStatus, history: Bool = true) throws -> TaskBoardScope {
            let base = F.catalog(rows)
            var project = try #require(base.projects.first)
            project.status = status
            let catalog = OmniCatalog(folders: [], projects: [project], taskIDs: base.taskIDs, parents: [:],
                                      tags: base.tags, plannedDates: base.plannedDates, displayOnly: base.displayOnly,
                                      completionStates: base.completionStates, taskMeta: base.taskMeta, tagMeta: base.tagMeta)
            return try TaskBoardScope(items: rows, catalog: catalog, version: UUID(), enabled: true,
                                      now: Sample.now, includeCompletedHistory: history)
        }
        let closed = try scope(.done)
        #expect(closed.cards[finished.id]?.closedProject == true)
        #expect(try board(closed).displayed == [finished.id])
        #expect(try scope(.done, history: false).cards.isEmpty)
        #expect(try scope(.dropped).cards.isEmpty)
    }

    @Test("重复任务按执行实例分开，跨午夜的投入独立归日，完成按实际日期计一次")
    func recurringHistory() throws {
        var next = F.item(Sample.series)
        next.reviewID = UUID()
        next.planned = Sample.day
        var recent = F.item(Sample.recent)
        recent.title = next.title
        recent.reviewID = next.id
        recent.status = .done
        recent.planned = PlanPolicy.calendar.startOfDay(for: Sample.before)
        recent.completed = Sample.now
        try recent.recordWork(.init(kind: .manual, spans: [.init(start: Sample.before, end: Sample.now)]))
        var earlier = F.item(Sample.earlier)
        earlier.title = next.title
        earlier.reviewID = earlier.id
        earlier.status = .done
        earlier.completed = Sample.day
        let items = [next, earlier, recent]
        var catalog = F.catalog(items)
        catalog.completionStates?[Sample.series] = .init(repeating: true, past: false, modified: nil)
        catalog.completionStates?[Sample.earlier] = Sample.past
        catalog.completionStates?[Sample.recent] = Sample.past
        let current = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true, now: Sample.now)
        #expect(current.order == [next.reviewIdentity])

        let scope = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true,
                                       now: Sample.now, includeCompletedHistory: true)
        #expect(scope.cards[next.reviewIdentity]?.isHistorical == false)
        #expect(scope.cards[recent.reviewIdentity]?.isHistorical == true)
        #expect(scope.cards[recent.reviewIdentity]?.item == recent)
        let today = try board(scope)
        let instances = [recent.reviewIdentity, earlier.reviewIdentity]
        #expect(today.done == instances)
        #expect(today.summary.done == instances.count && today.summary.total == items.count)
        #expect(today.summary.actualSeconds == Sample.seconds)
        #expect(Set(today.location.keys) == [next.reviewIdentity])
        #expect(throws: Problem.self) { try today.moving(recent.reviewIdentity, to: .queue, before: nil) }

        let previous = try board(scope, on: Sample.before)
        #expect(previous.displayed.isEmpty && previous.summary.total == .zero)
        #expect(previous.summary.actualSeconds == Sample.seconds)
        #expect(previous.summary.actualSeconds + today.summary.actualSeconds == recent.actualSeconds)
    }

    @Test("历史父任务下只展示实际完成的末级实例，不从排期推算缺失的完成日")
    func historicalParent() throws {
        var parent = F.item(Sample.parent)
        parent.status = .done
        parent.completed = Sample.now
        var child = F.item(Sample.child)
        child.status = .done
        child.completed = Sample.day
        var open = F.item(Sample.cleared)
        open.planned = Sample.day
        var unknown = F.item(Sample.unknown)
        unknown.status = .done
        unknown.planned = Sample.day
        let items = [parent, child, open, unknown]
        var catalog = F.catalog(items, parents: [Sample.child: Sample.parent, Sample.cleared: Sample.parent])
        catalog.completionStates?[Sample.parent] = Sample.past
        let scope = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true,
                                       now: Sample.now, includeCompletedHistory: true)
        #expect(scope.cards[child.id]?.isHistorical == true)
        #expect(scope.cards[parent.id] == nil && scope.cards[open.id] == nil)
        let result = try board(scope)
        #expect(result.displayed == [child.id] && result.done == [child.id])
        #expect(result.completedOutline.rows.map(\.id) == [parent.reviewIdentity, child.reviewIdentity])
        #expect(result.completedOutline.rows.first?.title == parent.title)
        #expect(result.summary.done == result.done.count && result.summary.total == result.done.count)
    }

    @Test("继承上级计划日只影响展示，手动清除排期的子任务不再继承")
    func inheritedSchedule() throws {
        var parent = F.item(Sample.parent)
        parent.planned = Sample.day
        parent.remotePlan = Sample.day
        let child = F.item(Sample.child)
        var cleared = F.item(Sample.cleared)
        cleared.remotePlan = Sample.day
        let items = [child, cleared, parent]
        var catalog = F.catalog(items, parents: [Sample.child: Sample.parent, Sample.cleared: Sample.parent])
        catalog.plannedDates = [Sample.parent: Sample.day, Sample.cleared: Sample.day]
        let scope = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true,
                                       now: Sample.now, includeCompletedHistory: true)
        let inherited = try #require(scope.cards[child.id])
        #expect(inherited.inheritedDay == Sample.day && inherited.item == child)
        let removed = try #require(scope.cards[cleared.id])
        #expect(removed.inheritedDay == nil && removed.item == cleared)
        #expect(try board(scope).displayed == [child.id])
    }

    @Test("历史分支的普通子项与分组均不占用时段，也不能抵消当前父项的占用")
    func historicalOccupancy() throws {
        func timed(_ id: String) -> PlanItem {
            var item = F.item(id)
            item.planned = Sample.day
            item.plannedClock = Sample.clock
            return item
        }
        let live = timed(Sample.parent)
        let old = timed(Sample.earlier)
        let group = timed(Sample.oldGroup)
        let leaf = timed(Sample.oldLeaf)
        let items = [live, old, group, leaf, F.item(Sample.child)]
        var catalog = F.catalog(items, parents: [
            Sample.earlier: Sample.parent, Sample.oldGroup: Sample.earlier,
            Sample.oldLeaf: Sample.earlier, Sample.child: Sample.oldGroup
        ])
        catalog.completionStates?[Sample.earlier] = Sample.past
        for includeHistory in [false, true] {
            let scope = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true,
                                           now: Sample.now, includeCompletedHistory: includeHistory)
            #expect(scope.cards.isEmpty)
            let occupied = try scope.occupiedTasks(excluding: nil, items: items, catalog: catalog, preferences: .init())
            #expect(occupied == [live])
        }
    }

    @Test("扩展、来源、工作范围和搜索均限制历史卡片与实际用时")
    func historyVisibility() throws {
        var history = F.item(Sample.earlier)
        history.reviewID = history.id
        history.status = .done
        history.completed = Sample.now
        try history.recordWork(.init(kind: .manual, spans: [.init(start: Sample.day, end: Sample.now)]))
        let local = PlanItem(title: Sample.local, planned: Sample.day)
        let items = [history, local]
        var catalog = F.catalog(items)
        catalog.completionStates?[Sample.earlier] = Sample.past
        func filtered(enabled: Bool = true, preferences: PlanPreferences = .init(),
                      filter: PlanFilter = .init(), query: String = "") throws -> TaskBoardProjection {
            let scope = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: enabled,
                                           preferences: preferences, filter: filter, now: Sample.now,
                                           includeCompletedHistory: true)
            return try TaskBoardProjection(scope: scope, state: .init(), query: query,
                                           period: TaskBoardPeriod(unit: .day, focus: Sample.day))
        }
        let all = try filtered()
        #expect(all.done == [history.reviewIdentity] && all.summary.actualSeconds == Sample.seconds)
        var limited = PlanPreferences()
        limited.workScope.excludedProjects = [F.facet.id]
        for result in try [filtered(enabled: false), filtered(preferences: limited),
                           filtered(filter: .init(source: .local)), filtered(query: Sample.local)] {
            #expect(result.displayed == [local.id] && result.done.isEmpty)
            #expect(result.summary.done == .zero && result.summary.actualSeconds == .zero)
        }

        // A source filter must not mask a session duplicated onto another task.
        var duplicate = local
        duplicate.workLog = history.workLog
        duplicate.actualMinutes = history.actualMinutes
        #expect(throws: Problem.self) {
            try TaskBoardScope(items: [history, duplicate], catalog: catalog, version: UUID(), enabled: true,
                               filter: .init(source: .local), now: Sample.now, includeCompletedHistory: true)
        }
    }
}
