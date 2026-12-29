import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("跨时区分段归日与空档保护")
struct TodayCivilDayTests {
    private enum F {
        static let east = "Asia/Shanghai", west = "Europe/London"
        static let date = DateComponents(year: 2026, month: 12, day: 29)
        static let first = PlanCapacitySettings().workdayStart
        static let second = PlanClock(hour: 11, minute: .zero)
        static let title = "练习", minutes = 30, count = 2, one = 1
    }

    private let east: Calendar, west: Calendar
    private let prior: Date, day: Date, next: Date, task: PlanItem

    init() throws {
        var origin = PlanPolicy.calendar, current = origin
        origin.timeZone = try #require(TimeZone(identifier: F.east))
        current.timeZone = try #require(TimeZone(identifier: F.west))
        east = origin
        west = current
        let original = try #require(origin.date(from: F.date))
        let local = try #require(current.date(from: F.date))
        day = local
        prior = try #require(current.date(byAdding: .day, value: WeekPolicy.prior, to: local))
        next = try #require(current.date(byAdding: .day, value: WeekPolicy.next, to: local))
        var item = PlanItem(title: F.title, estimatedMinutes: PlanCapacitySettings.defaultWorkMinutes)
        try item.setScheduleParts([
            .init(day: original, clock: F.first, minutes: F.minutes, schedulePinned: true),
            .init(day: original, clock: F.second, minutes: F.minutes)
        ], calendar: origin)
        task = item
    }

    @Test("异区钟点不能推导空档，只保留分段原民用日的容量，并放行无关日期")
    func availability() throws {
        let span = DateInterval(start: prior, end: next)
        let result = try GanttSlotPlan(range: span, now: prior, settings: .init(), feed: .init(status: .off),
            enabled: false, readable: false, scheduled: [task], catalog: nil, calendar: west,
            includeWeekends: true, meetingBudget: .civilDay, includeFullDays: true)
        #expect(result.capacitySummaries.map(\.date) == [prior, day])
        #expect(result.capacitySummaries.map(\.scheduledMinutes) == [.zero, F.minutes * F.count])
        #expect(result.capacitySummaries.map(\.scheduledCount) == [.zero, F.one])
        #expect(result.days.count == F.one)
        let gap = try #require(result.days.first?.gaps.first)
        #expect(west.isDate(gap.start, inSameDayAs: prior) && gap.end <= day)
    }

    @Test("晨间、收尾和提前完成不采用首段镜像的绝对午夜")
    func routines() throws {
        func morning(_ date: Date) throws -> DayRoutineModel.MorningSnapshot {
            try DayRoutineModel.morning(in: [task], today: date, catalog: nil, preferences: .init(),
                filter: .init(scope: .day, focus: date), calendar: west)
        }
        func closing(_ item: PlanItem, _ date: Date) throws -> DayRoutineModel.EveningSnapshot {
            try DayRoutineModel.eveningSummary(in: [item], today: date, catalog: nil, preferences: .init(),
                filter: .init(scope: .day, focus: date), calendar: west, now: next)
        }
        #expect(try morning(prior).existing.isEmpty)
        #expect(try morning(day).existing == [task])
        #expect(try morning(next).carryover == [task])
        #expect(try closing(task, prior).remainingToday.isEmpty)
        let summary = try closing(task, day)
        #expect(summary.remainingToday == [task])
        #expect(summary.totalEstimatedMinutes == F.count * F.minutes)
        var done = task
        done.status = .done
        done.completed = prior
        #expect(try closing(done, prior).early == F.one)
    }

    @Test("启用满额日仅返回物理空档，保留同区固定时段，不增加项数和分钟预算")
    func fullDay() throws {
        let original = try #require(task.planned)
        let range = try #require(east.dateInterval(of: .day, for: original))
        for mode in PlanCapacitySettings.Mode.allCases {
            var settings = PlanCapacitySettings()
            settings.mode = mode
            settings.dailyCountLimit = F.one
            settings.dailyWorkMinutes = F.minutes * F.count
            func result(_ includeFullDays: Bool) throws -> GanttSlotPlan {
                try GanttSlotPlan(range: range, now: original, settings: settings, feed: .init(status: .off),
                    enabled: false, readable: false, scheduled: [task], catalog: nil, calendar: east,
                    includeWeekends: true, meetingBudget: .civilDay, includeFullDays: includeFullDays)
            }
            #expect(try result(false).days.isEmpty)
            let expanded = try result(true)
            let candidate = try #require(expanded.days.first)
            #expect(candidate.availableMinutes == .zero && !candidate.gaps.isEmpty)
            #expect(expanded.capacitySummaries.first?.scheduledCount == F.one)
            for part in try #require(task.scheduleParts) {
                let busy = try part.interval(calendar: east)
                #expect(candidate.gaps.allSatisfy { $0.end <= busy.start || $0.start >= busy.end })
            }
        }
    }
}
