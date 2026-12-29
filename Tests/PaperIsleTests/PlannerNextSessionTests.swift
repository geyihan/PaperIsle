import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("从第二象限安排下一次")
struct PlannerNextSessionTests {
    private enum Sample {
        static let monday = "2026-12-28", title = "练习"
        static let estimate = PlanClock.minutesPerHour, spent = PlanCapacitySettings.defaultBlock
        static let clock = PlanCapacitySettings().workdayStart
        static let east = "Asia/Tokyo", west = "Asia/Shanghai"
        static let single = 1
        static let shortBlock = 15, elapsed = 20, logged = 10
    }

    @Test("未估时任务按当前默认时长判断进行中，结束后可以手填下次用时")
    func configuredBlock() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let start = try #require(Sample.clock.exactDate(on: day))
        let now = try #require(PlanPolicy.calendar.date(byAdding: .minute, value: Sample.elapsed, to: start))
        let task = PlanItem(title: Sample.title, planned: day, plannedClock: Sample.clock,
                            actualMinutes: Sample.logged)
        func input(_ block: Int) -> SmartBatchInput {
            var settings = PlanCapacitySettings()
            settings.defaultBlockMinutes = block
            return SmartBatchInput(source: .nextSession, day: day, version: UUID(), omniEnabled: false,
                                   items: [task], now: now, settings: settings)
        }
        #expect(input(PlanCapacitySettings.defaultBlock).exclusion(task) != nil)
        let short = input(Sample.shortBlock)
        #expect(short.exclusion(task) == nil)
        var draft = SmartBatchPanelDraft(input: short)
        draft.select(task.id, checked: true)
        #expect(throws: Problem.self) { try draft.request(for: short) }
        draft.durations[task.id] = String(Sample.shortBlock)
        let request = try draft.request(for: short)
        #expect(request.minutes == [task.id: Sample.shortBlock])
    }

    @Test("普通任务只预留剩余时间，再次打开不会创建第二份排期")
    func reserveOnce() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let day = try WeekPolicy.decode(Sample.monday)
        let task = PlanItem(title: Sample.title, estimatedMinutes: Sample.estimate, actualMinutes: Sample.spent)
        let input = SmartBatchInput(source: .nextSession, day: day, version: UUID(), omniEnabled: false,
                                    items: [task], now: day)
        var draft = SmartBatchPanelDraft(input: input)
        let request = try draft.request(for: input)
        let left = Sample.estimate - Sample.spent
        #expect(request.minutes == [task.id: left])
        #expect(request.remaining.isEmpty)
        func preview() throws -> SmartBatchPlan {
            try SmartBatchPlan(request: request, now: day, feed: .init(status: .off), enabled: false,
                               readable: false, items: [task], catalog: nil, preferences: .init(),
                               dependencies: [], archive: .init(home: home))
        }
        let plan = try preview()
        let updates = try plan.updates(refreshed: preview(), now: day)
        let next = try #require(updates.first)
        #expect(updates.count == Sample.single && next.id == task.id)
        #expect(next.estimatedMinutes == task.estimatedMinutes && next.actualSeconds == task.actualSeconds)
        #expect(next.scheduledPartMinutes == left && next.scheduleParts?.count == Sample.single)
        let step = try #require(PlanNextStep(item: next, now: day))
        #expect(step.action == nil && step.gapMinutes == .zero && step.nextStart != nil)
        #expect(input.exclusion(next) != nil)
        draft.durations[task.id] = String(Sample.estimate)
        #expect(throws: Problem.self) { try draft.request(for: input) }
    }

    @Test("未来预留、进行中时段、固定排期与外部已投入任务不能经普通下次安排覆盖")
    func existingWork() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let now = try #require(Sample.clock.exactDate(on: day))
        var task = PlanItem(title: Sample.title, planned: day, plannedClock: Sample.clock,
                            estimatedMinutes: Sample.estimate, actualMinutes: Sample.spent)
        func refused(_ item: PlanItem, _ date: Date) -> Bool {
            let input = SmartBatchInput(source: .nextSession, day: date, version: UUID(), omniEnabled: true,
                                        items: [item], now: date)
            return input.exclusion(item) != nil && SmartBatchPanelDraft(input: input).selected.isEmpty
        }
        #expect(refused(task, day))
        #expect(refused(task, now))
        task.plannedClock = nil
        #expect(refused(task, now))
        task.planned = nil
        task.schedulePinned = true
        #expect(refused(task, now))
        task.schedulePinned = nil
        task.origin = .omniFocus
        task.remoteID = Sample.title
        #expect(refused(task, now))
    }

    @Test("异时区分段按原民用日期展示，不用旧时钟推断本地进行中")
    func originalDay() throws {
        var east = PlanPolicy.calendar, west = east
        east.timeZone = try #require(TimeZone(identifier: Sample.east))
        west.timeZone = try #require(TimeZone(identifier: Sample.west))
        let stamp = try WeekPolicy.decode(Sample.monday)
        let original = east.startOfDay(for: stamp)
        var task = PlanItem(title: Sample.title, estimatedMinutes: Sample.estimate)
        try task.setScheduleParts([.init(day: original, clock: Sample.clock, minutes: Sample.spent)], calendar: east)
        let part = try #require(task.scheduleParts?.first)
        let displayed = try #require(part.displayDay(in: west))
        #expect(west.startOfDay(for: part.day) != displayed)
        #expect(west.component(.day, from: displayed) == east.component(.day, from: part.day))
        #expect(PlanNextStep(item: task, now: displayed, calendar: west) == nil)
        if !part.uses(PlanPolicy.calendar.timeZone) {
            let now = try #require(Sample.clock.exactDate(on: original))
            let period = TaskBoardPeriod(focus: try #require(part.displayDay(in: PlanPolicy.calendar)))
            let card = TaskBoardScope.Card(item: task, parent: nil, action: .ready, deadline: nil, execution: .todo)
            let metrics = period.metrics(for: card, now: now)
            #expect(metrics.inPeriod && metrics.partCount == Sample.single)
            #expect(TaskBoardCardDetail(card, metrics: metrics, period: period).schedule == PlannerCardUI.checkZone)
            #expect(PlanExecution(task, at: now, catalog: nil, settings: .init()).status == .todo)
        }
    }
}
