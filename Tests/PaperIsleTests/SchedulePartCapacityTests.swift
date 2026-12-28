import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("分段任务的每日容量与周负荷")
struct SchedulePartCapacityTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let first = PlanClock(hour: 9, minute: .zero)
        static let second = PlanClock(hour: 20, minute: .zero)
        static let hour = PlanClock.minutesPerHour, lesson = hour / 2, quiz = hour / 4
        static let estimate = hour * 3, actual = 17
        static let single = 1, pair = 2
        static let title = "阅读与练习", group = "一周课程", followUp = "整理笔记"
    }

    private typealias S = Sample
    private let start: Date, last: Date, prior: Date, week: [Date]

    init() throws {
        let monday = try WeekPolicy.decode(S.monday)
        let days = PlanFilter(scope: .week, focus: monday).dates
        start = monday
        last = try #require(days.last)
        prior = try #require(WeekPolicy.shift(monday, by: WeekPolicy.prior))
        week = days
    }

    private func course() throws -> PlanItem {
        var item = PlanItem(title: S.title, estimatedMinutes: S.estimate, actualMinutes: S.actual)
        try item.setScheduleParts([
            .init(day: prior, clock: S.first, minutes: S.hour),
            .init(day: start, clock: S.first, minutes: S.lesson),
            .init(day: start, clock: S.second, minutes: S.quiz),
            .init(day: last, clock: S.second, minutes: S.lesson)
        ])
        return item
    }

    @Test("首段跨周、同日两段及重复行均不叠加总估时或实耗", arguments: PlanCapacitySettings.Mode.allCases)
    func load(_ mode: PlanCapacitySettings.Mode) throws {
        let item = try course()
        let daily = DayCapacityEngine.summarize(days: week, items: [item, item], catalog: nil, settings: .init(mode: mode))
        let monday = try #require(daily[start])
        let sunday = try #require(daily[last])
        #expect(monday.scheduledMinutes == S.lesson + S.quiz && monday.scheduledCount == S.single)
        #expect(sunday.scheduledMinutes == S.lesson && sunday.scheduledCount == S.single)
        #expect(daily[prior] == nil)
        let load = WeekDashboardLoad(start: start, capacities: daily)
        #expect(load.days.count == PlanPolicy.weekDays && load.unestimated == .zero)
        #expect(load.used == (mode == .hours ? S.lesson + S.quiz + S.lesson : S.pair))
    }

    @Test("分段子任务不叠加父级负荷，结束或取消后不再预留")
    func parentAndStatus() throws {
        let parent = PlanItem(title: S.group, planned: start, estimatedMinutes: S.estimate)
        var child = try course()
        child.localParentID = parent.id
        let daily = DayCapacityEngine.summarize(days: week, items: [parent, child], catalog: nil)
        #expect(daily[start]?.scheduledMinutes == S.lesson + S.quiz)
        #expect(daily[start]?.scheduledCount == S.single)
        for status in [PlanStatus.done, .cancelled] {
            child.status = status
            child.completed = status == .done ? last : nil
            let closed = DayCapacityEngine.summarize(days: week, items: [child], catalog: nil)
            #expect(closed.values.allSatisfy { $0.scheduledMinutes == .zero && $0.scheduledCount == .zero })
        }
    }

    @Test("批量改期保留已有分段的目标日占用，不允许移动首段镜像")
    func movePreview() throws {
        let item = try course()
        let followUp = PlanItem(title: S.followUp, planned: prior, estimatedMinutes: S.quiz)
        let preview = try MoveCapacity(items: [item, followUp], changes: [followUp.id: start])
        let day = try #require(preview.days.first)
        #expect(day.before.scheduledMinutes == S.lesson + S.quiz)
        #expect(day.after.scheduledMinutes == S.lesson + S.quiz + S.quiz)
        #expect(day.after.scheduledCount == S.pair)
        #expect(throws: Problem.self) { try MoveCapacity(items: [item], changes: [item.id: start]) }
    }

    @Test("最后一段过后才标记计划已过")
    func overdue() throws {
        let item = try course()
        let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
        let open = WeekDashboardOverdue(rows: [item], today: last)
        #expect(open.count == .zero && open.longest == .zero)
        #expect(!WeekPlanBreakdown.overdue.matches(item, today: last))
        let slipped = WeekDashboardOverdue(rows: [item], today: next)
        #expect(slipped.count == S.single && slipped.longest == S.single)
        #expect(WeekPlanBreakdown.overdue.matches(item, today: next))
    }
}
