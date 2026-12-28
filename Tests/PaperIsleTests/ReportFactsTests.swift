import Foundation
import Testing
@testable import PaperIsle

@Suite("工作报告周期与实例")
struct ReportFactsTests {
    @Test("跨任务用时重复时停止汇总，同一交付任务重复出现时只计一次")
    func overlappingEffort() throws {
        let now = Date.now
        let period = try ReportPeriod(unit: .month, focus: now, now: now)
        let seconds = PlanWorkPolicy.secondsPerMinute / 2
        let span = PlanWorkSpan(start: now.addingTimeInterval(-TimeInterval(seconds)), end: now)
        var first = PlanItem(title: "第一项", status: .done, completed: now)
        var second = PlanItem(title: "第二项", status: .done, completed: now)
        try first.recordWork(.init(kind: .focus, spans: [span]))
        try second.recordWork(.init(kind: .focus, spans: [span]))
        let facts = try ReportFacts(period: period, items: [first])
        #expect(facts.actualSeconds == seconds && facts.recorded == 1 && facts.minutes == .zero)
        let totals = try DeliveryTotals(items: [first, first], now: now)
        #expect(totals.actualSeconds == seconds && totals.actualCount == 1 && totals.actualMinutes == .zero)
        #expect(throws: (any Error).self) { try ReportFacts(period: period, items: [first, second]) }
        #expect(throws: (any Error).self) { try DeliveryTotals(items: [first, second], now: now) }
    }

    @Test func boundaries() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        var cal = PlanPolicy.calendar
        cal.timeZone = zone
        func day(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
            try #require(cal.date(from: DateComponents(year: year, month: month, day: day)))
        }
        let now = try day(2024, 4, 12), leap = try day(2024, 2, 29)
        let quarter = try ReportPeriod(unit: .quarter, focus: leap, now: now, zone: zone)
        #expect(quarter.start == (try day(2024, 1, 1)))
        #expect(quarter.end == (try day(2024, 4, 1)))
        #expect(!quarter.contains(quarter.end))
        let winter = try ReportPeriod(unit: .quarter, focus: day(2023, 12, 31), now: now, zone: zone)
        #expect(winter.end == quarter.start)
        let week = try ReportPeriod(unit: .week, focus: day(2024, 3, 10), now: now, zone: zone)
        #expect(week.start == (try day(2024, 3, 4)))
        #expect(week.end == (try day(2024, 3, 11)))
        #expect(throws: (any Error).self) { try ReportPeriod(unit: .month, focus: quarter.nextEnd, now: now, zone: zone) }
    }

    @Test func reconciliation() throws {
        let now = PlanPolicy.calendar.startOfDay(for: .now).addingTimeInterval(60)
        let period = try ReportPeriod(unit: .month, focus: now, now: now)
        let base = PlanItem(title: "本期", status: .done, planned: period.start, completed: now, actualMinutes: 20)
        let earlier = PlanItem(title: "跨期", status: .done, planned: period.start.addingTimeInterval(-1),
                               completed: period.start, extra: true)
        let noPlan = PlanItem(title: "临时", status: .done, completed: now, extra: true)
        let pending = PlanItem(title: "待办", planned: period.end, due: period.start)
        let invalid = [PlanItem(title: "无时间", status: .done),
                       PlanItem(title: "未来", status: .done, completed: now.addingTimeInterval(1), extra: true),
                       PlanItem(title: "取消", status: .cancelled, planned: period.start),
                       PlanItem(title: "失联", status: .done, completed: now, missing: true)]
        let facts = try ReportFacts(period: period, items: [base, earlier, noPlan, pending] + invalid, parents: [base.id])
        #expect(facts.completed.count == 3 && facts.leaf == 2)
        #expect(facts.unscheduled == 1 && facts.carried == 1)
        #expect(facts.finished == 1 && facts.planned == 1)
        #expect(facts.recorded == 1 && facts.minutes == 20)
        #expect(facts.upcoming == [pending] && facts.overdue == [pending])
        #expect(facts.extra == 2)
        var duplicate = earlier
        duplicate.reviewID = base.id
        #expect(throws: (any Error).self) { try ReportFacts(period: period, items: [base, duplicate]) }
        var outlier = base
        outlier.actualMinutes = .max
        #expect(throws: (any Error).self) { try ReportFacts(period: period, items: [outlier]) }
    }
}
