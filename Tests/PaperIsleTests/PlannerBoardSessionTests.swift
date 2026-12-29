import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("看板与四象限的定位和恢复")
@MainActor
struct PlannerBoardSessionTests {
    private typealias F = ActionFixture
    private enum Sample {
        static let today = PlanPolicy.calendar.startOfDay(for: F.now)
        static let tomorrow = TaskBoardPeriod(focus: today).interval.end
        static let search = "章节", rail = "待分类", column = "准备复习"
        static let series = "practice", history = "practice.1"
        static let group = "topic", work = "整理记录", study = "学习笔记"
        static let project = "侧栏项目"
        static let partMinutes = 15, clock = PlanClock(hour: 9, minute: .zero)
    }

    @Test("连续跳转后一次返回原看板，分段、工时和原筛选均保留")
    func restoreBoard() throws {
        let session = PlannerBoardSession()
        let period = TaskBoardPeriod(unit: .week, focus: Sample.today, subset: .done)
        let top = UUID()
        session.board = .init(period: period, query: Sample.search, top: [.doing: top], time: F.now)
        var item = PlanItem(title: Sample.study)
        let first = PlanSchedulePart(day: Sample.today, clock: Sample.clock, minutes: Sample.partMinutes)
        let next = PlanSchedulePart(day: Sample.tomorrow, clock: Sample.clock, minutes: Sample.partMinutes)
        try item.setScheduleParts([first, next])
        let interval = try first.interval()
        try item.recordWork(.init(kind: .manual, spans: [.init(start: interval.start, end: interval.end)]))
        let other = PlanItem(title: Sample.work)
        let scope = try TaskBoardScope(items: [item, other], catalog: nil, version: UUID(), enabled: false,
                                       now: interval.end)
        let row = try #require(scope.cards[item.reviewIdentity])
        try session.locateOnBoard(row, now: interval.end)
        #expect(session.board.query.isEmpty)
        #expect(session.board.period.unit == .week && session.board.period.subset == .period)
        #expect(session.board.target?.matches(item) == true)
        let projection = try TaskBoardProjection(scope: scope, state: .init(), period: session.board.period)
        #expect(projection.displayed == [item.reviewIdentity])
        #expect(projection.summary.actualSeconds == item.actualSeconds)
        #expect(projection.metrics[row.id]?.totalParts == item.scheduleParts?.count)
        let otherRow = try #require(scope.cards[other.reviewIdentity])
        try session.locateOnBoard(otherRow, now: interval.end)
        #expect(session.board.period.subset == .unscheduled)
        #expect(session.board.target?.matches(other) == true)
        #expect(session.previousBoard?.query == Sample.search)
        session.restoreBoard()
        #expect(session.board.period == period && session.board.top[.doing] == top)
        #expect(session.board.query == Sample.search && session.board.target == nil)
        #expect(session.previousBoard == nil && row.item == item)
    }

    @Test("未分级和已完成可临时展开，保留原象限、滚动位置、分组与搜索条件")
    func restoreQuadrants() throws {
        let session = PlannerBoardSession()
        let config = PlanQuadrantConfig(groupMode: .flat, horizon: .noDate,
                                         showCompleted: false, hideUnavailable: true)
        let period = TaskBoardPeriod(unit: .month, focus: Sample.today)
        let top = UUID(), parent = UUID()
        let position = PlanQuadrantCard.Position(toggled: [Sample.project], folded: [parent], top: top)
        session.quadrants = .init(query: Sample.search, railQuery: Sample.rail, selected: .q3,
                                  display: config, period: period, positions: [.q3: position], time: F.now)
        let done = PlanItem(title: Sample.work, status: .done, completed: F.now)
        session.locateInQuadrants(done, grade: nil, config: config)
        let current = session.quadrants
        let display = try #require(current.display)
        #expect(current.target?.matches(done) == true && current.railOpen && display.showUnassignedRail)
        #expect(current.query.isEmpty && current.railQuery.isEmpty && current.period == nil)
        #expect(display.showCompleted && !display.hideUnavailable && display.horizon == .allActive)
        #expect(display.groupMode == config.groupMode)
        let next = PlanItem(title: Sample.study)
        session.locateInQuadrants(next, grade: .q2, config: config)
        #expect(session.quadrants.target?.matches(next) == true)
        #expect(session.quadrants.selected == .q2 && !session.quadrants.railOpen)
        session.restoreQuadrants()
        let restored = session.quadrants
        #expect(restored.selected == .q3 && restored.display == config && restored.period == period)
        #expect(restored.query == Sample.search && restored.railQuery == Sample.rail)
        #expect(restored.positions[.q3]?.top == top && restored.positions[.q3]?.folded == [parent])
        #expect(restored.positions[.q3]?.toggled == [Sample.project])
        #expect(restored.target == nil && session.previousQuadrants == nil)
    }

    @Test("跨夜首次进入先更新今天，手动日期及明确定位不随新日移动")
    func firstEntryAfterMidnight() throws {
        let session = PlannerBoardSession()
        let current = TaskBoardPeriod(focus: Sample.today)
        func focus() -> Date {
            session.board.periodAtEntry(now: Sample.tomorrow, zone: .current,
                                        locating: session.previousBoard != nil).focus
        }
        session.board = .init(period: current, time: F.now)
        #expect(focus() == Sample.tomorrow)
        let manual = try #require(current.shifting(WeekPolicy.prior))
        session.board.period = TaskBoardPeriod(focus: manual)
        #expect(focus() == manual)
        let item = PlanItem(title: Sample.study, planned: Sample.today)
        let row = TaskBoardScope.Card(item: item, parent: nil, action: .ready, deadline: nil, execution: .todo)
        try session.locateOnBoard(row, now: F.now)
        #expect(focus() == Sample.today)
    }

    @Test("同一执行实例从自动列移到新建指定列时重新定位")
    func creationScroll() {
        let execution = UUID()
        let source = TaskBoardView.ScrollTarget(execution: execution, lane: .queue)
        let destination = TaskBoardView.ScrollTarget(execution: execution, lane: .review)
        #expect(source != destination)
        #expect(destination == TaskBoardView.ScrollTarget(execution: execution, lane: .review))
        #expect(destination != TaskBoardView.ScrollTarget(execution: UUID(), lane: .review))
    }

    @Test("跨午夜时保留被定位任务的日期，返回原筛选时今天跟随新日，手动日期不动")
    func midnight() throws {
        let session = PlannerBoardSession()
        let current = TaskBoardPeriod(focus: Sample.today)
        let manual = try #require(current.shifting(WeekPolicy.prior))
        session.board = .init(period: current, time: F.now)
        session.quadrants = .init(period: current, time: F.now)
        let item = PlanItem(title: Sample.study, planned: Sample.today)
        let row = TaskBoardScope.Card(item: item, parent: nil, action: .ready, deadline: nil, execution: .todo)
        session.board.target = PlannerCardTarget(PlanItem(title: Sample.work, planned: Sample.today))
        try session.locateOnBoard(row, now: F.now)
        session.locateInQuadrants(item, grade: .q2, config: .init())
        session.refreshDates(now: Sample.tomorrow, zone: .current)
        #expect(session.board.period.focus == Sample.today)
        session.restoreBoard()
        session.restoreQuadrants()
        #expect(session.board.period.focus == Sample.tomorrow)
        #expect(session.quadrants.period?.focus == Sample.tomorrow)
        session.board = .init(period: TaskBoardPeriod(focus: manual), time: F.now)
        session.quadrants = .init(period: TaskBoardPeriod(focus: manual), time: F.now)
        session.refreshDates(now: Sample.tomorrow, zone: .current)
        #expect(session.board.period.focus == manual && session.quadrants.period?.focus == manual)
    }

    @Test("任务标识和本次执行必须同时匹配，禁止跳转到历史、下一次或已关闭项目")
    func executionIdentity() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        var current = F.item(Sample.series)
        current.reviewID = UUID()
        current.planned = Sample.today
        var past = F.item(Sample.history)
        past.title = current.title
        past.reviewID = current.id
        past.status = .done
        past.completed = F.now
        let items = [past, current]
        var catalog = F.catalog(items)
        catalog.completionStates?[Sample.history] = .init(repeating: false, past: true, modified: nil)
        catalog.completionStates?[Sample.series] = .init(repeating: true, past: false, modified: nil)
        let scope = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true,
                                       now: F.now, includeCompletedHistory: true)
        let index = try PlannerLaneIndex(archive: .init(home: home), scope: scope)
        let active = try #require(index.card(for: current))
        let historical = try #require(scope.cards[past.reviewIdentity])
        #expect(index.card(for: past) == nil)
        let session = PlannerBoardSession()
        try session.locateOnBoard(active, now: F.now)
        let target = try #require(session.board.target)
        #expect(target.matches(current) && !target.matches(past))
        var successor = current
        successor.reviewID = UUID()
        var different = current
        different.id = UUID()
        #expect(!target.matches(successor) && !target.matches(different))
        #expect(index.card(for: successor) == nil && index.card(for: different) == nil)
        #expect(throws: Problem.self) { try session.locateOnBoard(historical, now: F.now) }
        var closed = active
        closed.closedProject = true
        #expect(throws: Problem.self) { try session.locateOnBoard(closed, now: F.now) }
        #expect(session.board.target == target)
    }

    @Test("四象限显示已保存的列名和已完成列，不透出被来源筛选、禁用扩展或上级分组隐藏的任务")
    func laneVisibilityAndNames() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let study = PlanItem(title: Sample.study)
        try store.save(study, replacing: nil)
        let archive = TaskBoardArchive(home: home)
        let original = try archive.read()
        var state = original.state
        let review = try #require(state.columns.firstIndex { $0.id == .review })
        state.columns[review].title = Sample.column
        state.columns[review].positions = [study.reviewIdentity]
        let saved = try archive.save(state, replacing: original, store: store, version: store.generation)
        let remote = F.item(Sample.series)
        let parent = PlanItem(title: Sample.group)
        var done = PlanItem(title: Sample.work, status: .done, completed: F.now)
        done.localParentID = parent.id
        let items = [study, parent, remote, done]
        for enabled in [true, false] {
            let scope = try TaskBoardScope(items: items, catalog: F.catalog(items), version: store.generation,
                                           enabled: enabled, filter: enabled ? .init(source: .local) : .init(), now: F.now)
            let index = try PlannerLaneIndex(archive: archive, scope: scope)
            let row = try #require(index.card(for: study))
            let finished = try #require(index.card(for: done))
            #expect(index.title(for: row) == Sample.column)
            #expect(index.title(for: finished) == TaskBoardPolicy.finished)
            #expect(index.card(for: parent) == nil && index.card(for: remote) == nil)
            var stale = study
            stale.title = Sample.work
            #expect(index.card(for: stale) == nil)
            #expect(index.snapshot.state == saved.state)
        }
        #expect(try archive.read().state == saved.state)
        #expect(store.items == [study])
    }
}
