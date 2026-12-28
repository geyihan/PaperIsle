import Foundation
import Testing
@testable import PaperIsle

@Suite("周初计划和实际偏差对照")
struct WeekVarianceTests {
    private typealias History = WeekBaselineArchive.History
    private enum F {
        static let start = "2026-12-28"
        static let transitionWeeks = ["2025-03-03", "2025-03-31", "2025-09-29", "2025-10-27"]
        static let study = "练习题", work = "版本验证", other = "阅读", added = "临时整理"
        static let hour = 60, half = 30, estimate = 90, longer = 120, extra = 15
        static let first = PlanClock(hour: 8, minute: .zero)
        static let second = PlanClock(hour: 10, minute: .zero)
        static let unit = PlanWorkPolicy.secondsPerMinute
        static let prior = 14.75, after = 22.25, priorSeconds = 14, afterSeconds = 23
        static let one = 1, two = 2, three = 3, four = 4
        static let invalidRatio = "0/0"
    }

    private let start, prior, next: Date
    init() throws {
        let day = try WeekPolicy.decode(F.start)
        start = day
        prior = try #require(WeekPolicy.shift(day, by: WeekPolicy.prior))
        next = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
    }

    private func capture(_ items: [PlanItem], at date: Date) throws -> WeekBaseline {
        let period = try ReportPeriod(unit: .week, focus: date, now: date)
        return try WeekBaseline.capture(items: items, preferences: .init(), catalog: nil, period: period)
    }

    private func result(_ items: [PlanItem], _ weeks: [WeekBaseline], day: Date? = nil,
                        now: Date? = nil) throws -> WeekVariance {
        try WeekReflection(items: items, preferences: .init(), filter: .init(focus: day ?? start),
                           now: now ?? next, history: History(weeks: weeks)).analysis
    }

    private func offset(_ minutes: Int) -> Date {
        start.addingTimeInterval(TimeInterval(minutes * F.unit))
    }

    private func record(_ original: PlanItem, from: Int, to: Int) throws -> PlanItem {
        var item = original
        try item.recordWork(.init(kind: .manual, spans: [.init(start: offset(from), end: offset(to))]))
        item.status = .done
        item.completed = offset(to)
        return item
    }

    @Test("一项三段分属两周，同日两段只算一项，超估与少估互不抵消")
    func twoWeeks() throws {
        var study = PlanItem(title: F.study, estimatedMinutes: F.estimate)
        try study.setScheduleParts([
            .init(day: prior, clock: F.first, minutes: F.half),
            .init(day: start, clock: F.first, minutes: F.half),
            .init(day: start, clock: F.second, minutes: F.half)
        ])
        let older = try capture([study], at: prior)
        study.estimatedMinutes = F.longer
        let work = PlanItem(title: F.work, planned: start, estimatedMinutes: F.hour)
        var moved = PlanItem(title: F.other, planned: start, estimatedMinutes: F.half)
        let current = try capture([study, work, moved], at: start)
        moved.planned = next
        let course = try record(study, from: -F.half, to: F.estimate)
        let delivery = try record(work, from: F.estimate, to: F.longer)
        let extra = try record(PlanItem(title: F.added, extra: true),
                               from: F.longer, to: F.longer + F.extra)
        let items = [delivery, moved, extra, course]
        let periods = [older, current]
        let a = try result(items, periods, day: prior)
        let b = try result(items, periods)
        #expect(a.minutes == F.half && a.seconds == F.half * F.unit)
        #expect(a.estimates.isEmpty && a.planned == F.one && a.finished == .zero)
        #expect(b.planned == F.three && b.finished == F.two && b.removed == F.one)
        #expect(b.minutes == F.hour + F.hour + F.half && b.rows.count == F.four)
        let row = try #require(b.estimates.first(where: { $0.id == course.id }))
        #expect(row.original?.parts.count == F.two && row.original?.minutes == F.hour)
        #expect(row.seconds == F.estimate * F.unit && row.cumulative == F.longer * F.unit)
        #expect(row.estimate == F.estimate && row.estimatedAtCapture)
        #expect(b.comparable == F.two && b.overSeconds == F.half * F.unit && b.underSeconds == F.half * F.unit)
        #expect(b.outside == F.extra * F.unit && b.seconds == (F.longer + F.extra) * F.unit)
        #expect(b.trend.suffix(F.two).map(\.seconds) == [a.seconds, b.seconds])
        #expect(b.trend.last?.unlogged == F.one && b.trend.last?.delta == nil)
        #expect(b.projects.reduce(.zero) { $0 + $1.seconds } == b.seconds)
        #expect(b.findings.count == WeekVariance.Copy.maximumFindings)
        for item in items { #expect(!b.summary.contains(item.title)) }
    }

    @Test("跨周不足一秒的尾数归入下一周，暂停与无日期累计不混入每周投入")
    func fractional() throws {
        var item = PlanItem(title: F.study, planned: start, estimatedMinutes: F.half, actualMinutes: F.half)
        let end = start.addingTimeInterval(F.after)
        try item.recordWork(.init(kind: .focus, spans: [.init(start: start.addingTimeInterval(-F.prior), end: end)]))
        item.status = .done
        item.completed = end
        let previous = try result([item], [], day: prior)
        let now = try result([item], [])
        #expect(previous.seconds == F.priorSeconds && now.seconds == F.afterSeconds)
        #expect(now.estimates.first?.cumulative == F.half * F.unit + previous.seconds + now.seconds)
        #expect(!now.hasBaseline && now.trend.last?.minutes == nil && now.trend.last?.delta == nil)
    }

    @Test("留存缺估时不能用完工后补写的估时替代，未结束或有遗漏的周不显示节余")
    func coverage() throws {
        let item = PlanItem(title: F.study, planned: start)
        let missing = try capture([item], at: start)
        var estimated = item
        estimated.estimatedMinutes = F.hour
        let present = try capture([estimated], at: start)
        let done = try record(estimated, from: .zero, to: F.half)
        let first = try result([done], [missing])
        #expect(first.missing == F.one && first.comparable == .zero && first.estimates.first?.estimate == nil)
        #expect(first.trend.last?.delta == nil)
        let ongoing = try result([done], [present], now: offset(F.hour))
        #expect(ongoing.ongoing && ongoing.trend.last?.delta == nil)
        let week = try result([done], [present])
        #expect(week.trend.last?.delta == -F.half * F.unit)
        let unlogged = PlanItem(title: F.other, planned: start, estimatedMinutes: F.hour)
        let partial = try result([done, unlogged], [capture([estimated, unlogged], at: start)])
        #expect(partial.trend.last?.unlogged == F.one && partial.trend.last?.delta == nil)
    }

    @Test("仅有未排期投入时摘要不显示零分母，计划外时长只出现一遍")
    func unplannedSummary() throws {
        var task = PlanItem(title: F.other)
        try task.recordWork(.init(kind: .manual, spans: [.init(start: start, end: offset(F.half))]))
        let report = try result([task], [])
        let lines = report.summary.components(separatedBy: WeekReflection.Copy.lineBreak)
        #expect(report.planned == .zero && report.outside == F.half * F.unit)
        #expect(lines.filter { $0 == report.outsideText }.count == F.one)
        #expect(!report.summary.contains(F.invalidRatio))
        #expect(!report.summary.contains(task.title))
    }

    @Test("已有实耗但缺估时不提示再次补录，缺实际用时才提示核对时段")
    func missingEvidence() throws {
        let item = PlanItem(title: F.study, planned: start)
        let saved = try capture([item], at: start)
        let done = try record(item, from: .zero, to: F.half)
        let frozen = try result([done], [saved])
        let current = try result([done], [])
        let noLogs = PlanItem(title: F.study, status: .done, planned: start, completed: offset(F.half),
                              estimatedMinutes: F.hour)
        let missing = try result([noLogs], [])
        #expect(frozen.findings.first?.evidence == WeekVariance.Copy.noOriginalEstimate)
        #expect(current.findings.first?.evidence == WeekVariance.Copy.noCurrentEstimate)
        #expect(missing.findings.first?.evidence == WeekVariance.Copy.noDuration)
    }

    @Test("跨夏令时的周日到周一按真实经过秒数拆分，完成与整项偏差只归周一")
    func transitionWeeks() throws {
        let calendar = PlanPolicy.calendar
        for key in F.transitionWeeks {
            let first = try WeekPolicy.decode(key)
            let monday = try #require(WeekPolicy.shift(first, by: WeekPolicy.next))
            let sunday = try #require(calendar.date(byAdding: .day, value: WeekPolicy.prior, to: monday))
            let end = monday.addingTimeInterval(TimeInterval(F.half * F.unit))
            var task = PlanItem(title: F.study, planned: sunday, estimatedMinutes: F.hour)
            let snapshot = try capture([task], at: first)
            try task.recordWork(.init(kind: .manual, spans: [.init(start: sunday, end: end)]))
            task.status = .done
            task.completed = end
            let previous = try result([task], [snapshot], day: first, now: end)
            let current = try result([task], [snapshot], day: monday, now: end)
            #expect(previous.seconds == Int(monday.timeIntervalSince(sunday)))
            #expect(previous.finished == .zero && previous.estimates.isEmpty)
            #expect(current.seconds == F.half * F.unit && current.comparable == F.one)
            #expect(previous.seconds + current.seconds == task.actualSeconds)
            #expect(current.estimates.first?.cumulative == task.actualSeconds)
            #expect(current.trend.suffix(F.two).map(\.seconds) == [previous.seconds, current.seconds])
        }
    }

    @Test("下一周刚好零点留存的估时不得倒灌到提前完成的上一周")
    func nextCapture() throws {
        let task = PlanItem(title: F.study, planned: next, estimatedMinutes: F.hour)
        let future = try capture([task], at: next)
        var done = try record(task, from: .zero, to: F.half)
        done.estimatedMinutes = F.estimate
        let review = try result([done], [future])
        #expect(!review.hasBaseline && review.estimates.first?.estimatedAtCapture == false)
        #expect(review.estimates.first?.estimate == F.estimate)
    }
}
