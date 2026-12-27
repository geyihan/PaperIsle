import Foundation
import Testing
@testable import PaperIsle

@Suite("周计划摘要与状态明细")
struct WeekPlanSummaryTests {
    private enum Sample {
        static let week = DateComponents(year: 2026, month: 12, day: 21)
        static let lastDay = DateComponents(year: 2026, month: 12, day: 31)
        static let active = 9, waiting = 10, perDay = 3
        static let reason = "调整安排"
    }

    @Test("周列切换进行中不完成任务，也不开放外部或失效记录的状态操作")
    func localProgress() throws {
        let date = try #require(PlanPolicy.calendar.date(from: Sample.week))
        let task = PlanItem(title: Sample.reason, planned: date)
        let next = try #require(task.weekProgressTarget)
        #expect(next == .doing)
        let started = try PlanWorkflow.updating(task, status: next)
        #expect(started.weekProgressTarget == .todo && started.completed == nil)
        #expect(PlanStats([started]).running == 1 && PlanStats([started]).finished == .zero)
        let reset = try PlanWorkflow.updating(started, status: #require(started.weekProgressTarget))
        #expect(PlanStats([reset]).waiting == 1 && reset.planned == date)
        #expect(PlanItem(title: Sample.reason, origin: .markdown).weekProgressTarget == .doing)
        #expect(PlanItem(title: Sample.reason, origin: .omniFocus).weekProgressTarget == nil)
        #expect(PlanItem(title: Sample.reason, status: .done).weekProgressTarget == nil)
        #expect(PlanItem(title: Sample.reason, status: .cancelled).weekProgressTarget == nil)
        var lost = task
        lost.missing = true
        #expect(lost.weekProgressTarget == nil)
    }

    @Test("按标签取并集后，十九项计划的周进度、状态明细和每日计数一致")
    func filteredWeek() throws {
        let monday = try #require(PlanPolicy.calendar.date(from: Sample.week))
        let tag = try PlanFacet.local("学习")
        let second = try PlanFacet.local("实践")
        let filter = PlanFilter(scope: .week, focus: monday, selected: [tag.id, second.id])
        let dates = filter.dates
        let total = Sample.active + Sample.waiting
        try #require(dates.count == PlanPolicy.weekDays && dates.count * Sample.perDay >= total)
        var items = (0..<total).map { index in
            PlanItem(title: "计划 \(index)", status: index < Sample.active ? .doing : .todo,
                     planned: dates[index / Sample.perDay], tags: [tag, second])
        }
        items.append(PlanItem(title: "不在所选标签内", status: .done, planned: monday, completed: monday))
        items.append(PlanItem(title: "下周任务", planned: filter.interval.end, tags: [tag]))
        let page = try PlanProjection.make(items: items, preferences: .init(), filter: filter)
        let stats = page.stats
        #expect(stats.total == total && stats.finished == .zero && stats.rate == "0%")
        #expect(stats.running == Sample.active && stats.waiting == Sample.waiting)
        #expect(page.days.map(\.stats.total).reduce(.zero, +) == total)
        let active = page.rows.filter(WeekPlanBreakdown.running.matches)
        let waiting = page.rows.filter(WeekPlanBreakdown.waiting.matches)
        #expect(active.count == stats.running && waiting.count == stats.waiting)
        #expect(Set((active + waiting).map(\.id)) == Set(page.rows.map(\.id)))
        #expect(page.rows.filter(WeekPlanBreakdown.extra.matches).isEmpty)
    }

    @Test("只有临时工作时不生成计划完成率，未完成临时任务不混入计划内状态")
    func unplannedOnly() throws {
        let day = try #require(PlanPolicy.calendar.date(from: Sample.week))
        let done = PlanItem(title: "临时完成", status: .done, planned: day, completed: day, extra: true)
        let items = [
            done,
            PlanItem(title: "临时执行中", status: .doing, planned: day, extra: true),
            PlanItem(title: "临时未开始", planned: day, extra: true),
            PlanItem(title: "取消", status: .cancelled, planned: day)
        ]
        let filter = PlanFilter(scope: .week, focus: day, showCancelled: true)
        let page = try PlanProjection.make(items: items, preferences: .init(), filter: filter)
        #expect(page.stats.total == .zero && page.stats.fraction == .zero)
        #expect(page.stats.rate == PlanCalendarLayout.valueMissing && page.stats.extras == 1)
        #expect(page.rows.filter(WeekPlanBreakdown.extra.matches) == [done])
        #expect(page.rows.filter(WeekPlanBreakdown.running.matches).isEmpty)
        #expect(page.rows.filter(WeekPlanBreakdown.waiting.matches).isEmpty)
        for status in [PlanStatus.todo, .doing, .done] {
            let missing = PlanItem(title: "失联", origin: .omniFocus, status: status, planned: day,
                                   extra: status == .done, remoteID: "missing", missing: true)
            #expect(!WeekPlanBreakdown.running.matches(missing))
            #expect(!WeekPlanBreakdown.waiting.matches(missing))
            #expect(!WeekPlanBreakdown.extra.matches(missing))
        }
    }

    @Test("跨年推后按次计延期，首次排期、同日调整、提前和清空均不算延期")
    func delays() throws {
        let calendar = PlanPolicy.calendar
        let day = try #require(calendar.date(from: Sample.lastDay))
        let later = try #require(calendar.date(byAdding: .hour, value: 1, to: day))
        let next = try #require(calendar.date(byAdding: .day, value: 1, to: day))
        func move(_ from: Date?, _ to: Date?) -> PlanMove {
            PlanMove(from: from, to: to, reason: Sample.reason, at: day)
        }
        let delay = move(later, next)
        let history = [move(nil, day), move(day, later), delay, move(next, later), delay, move(next, nil)]
        let normal = PlanStats([PlanItem(title: "多次调整", moves: history)])
        #expect(normal.delayed == 2 && normal.postponed == 5)
        let other = PlanStats([
            PlanItem(title: "临时", planned: next, extra: true, moves: [delay]),
            PlanItem(title: "取消", status: .cancelled, planned: next, moves: [delay]),
            PlanItem(title: "失联", origin: .omniFocus, planned: next, remoteID: "missing",
                     missing: true, moves: [delay])
        ])
        #expect(other.delayed == 1 && other.postponed == 1)
    }
}
