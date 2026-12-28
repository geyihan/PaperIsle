import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("分段排期的空档与手动冲突")
struct SegmentOccupancyTests {
    private enum Fixture {
        static let monday = "2026-12-28"
        static let start = PlanClock(hour: 11, minute: .zero)
        static let lunch = PlanClock(hour: 12, minute: .zero)
        static let afternoon = PlanClock(hour: 13, minute: .zero)
        static let end = PlanClock(hour: 14, minute: .zero)
        static let hour = PlanClock.minutesPerHour
        static let dailyMinutes = end.totalMinutes - start.totalMinutes
        static let estimate = dailyMinutes + hour
        static let study = "课程练习"
        static let pending = PlanItem(title: "准备材料", estimatedMinutes: hour)
        static let reading = "午间阅读"
        static let oneTask = 1, twoTasks = 2
        static let onlyOne = "\(oneTask) 项任务"
        static let settings = PlanCapacitySettings(dailyWorkMinutes: dailyMinutes, workdayStart: start, workdayEnd: end)
    }
    private typealias F = Fixture

    private let monday: Date
    private let tuesday: Date
    private let stop: Date
    private let study: PlanItem

    init() throws {
        let calendar = PlanPolicy.calendar
        let first = try WeekPolicy.decode(F.monday)
        let next = try #require(calendar.date(byAdding: .day, value: WeekPolicy.next, to: first))
        stop = try #require(calendar.date(byAdding: .day, value: WeekPolicy.next, to: next))
        monday = first
        tuesday = next
        // One hour remains unscheduled. It must not be charged to either day.
        var item = PlanItem(title: F.study, estimatedMinutes: F.estimate)
        try item.setScheduleParts([
            .init(day: first, clock: F.start, minutes: F.hour),
            .init(day: first, clock: F.afternoon, minutes: F.hour),
            .init(day: next, clock: F.start, minutes: F.hour)
        ])
        study = item
    }

    private func plan(_ tasks: [PlanItem], settings: PlanCapacitySettings = F.settings,
                      from day: Date? = nil,
                      budget: GanttSlotPlan.MeetingBudget = .workingHours) throws -> GanttSlotPlan {
        let search = DateInterval(start: day ?? monday, end: stop)
        return try GanttSlotPlan(range: search, now: search.start, settings: settings, feed: .init(status: .off),
                                 enabled: false, readable: false, scheduled: tasks, catalog: nil, meetingBudget: budget)
    }

    private func lunch(on day: Date) throws -> DateInterval {
        let start = try #require(F.lunch.exactDate(on: day))
        let end = try #require(F.afternoon.exactDate(on: day))
        return DateInterval(start: start, end: end)
    }

    @Test("首段早于查询范围时仍应避开后续分段")
    func laterOnly() throws {
        let result = try plan([study], from: tuesday)
        let expected = try lunch(on: tuesday)
        #expect(result.days.map(\.availableMinutes) == [F.dailyMinutes - F.hour])
        #expect(try result.slots(for: F.pending) == [expected])
    }

    @Test("按日只扣已排入的分钟，保留段间空档，次日也避开已有时段")
    func segmentMinutes() throws {
        let expected = try [lunch(on: monday), lunch(on: tuesday)]
        for budget in [GanttSlotPlan.MeetingBudget.workingHours, .civilDay] {
            let result = try plan([study], budget: budget)
            #expect(result.days.map(\.availableMinutes) == [F.hour, F.dailyMinutes - F.hour])
            #expect(try result.slots(for: F.pending) == expected)
            #expect(try result.slots(for: study).isEmpty)
            #expect(!result.hasFloatingWork && !result.hasDefaultBlocks)
        }
    }

    @Test("按项数限制时同一任务每天只占一项")
    func uniqueDailyCount() throws {
        var settings = F.settings
        settings.mode = .count
        settings.dailyCountLimit = F.oneTask
        #expect(try plan([study], settings: settings).slots(for: F.pending).isEmpty)
        settings.dailyCountLimit = F.twoTasks
        let expected = try [lunch(on: monday), lunch(on: tuesday)]
        #expect(try plan([study], settings: settings).slots(for: F.pending) == expected)
    }

    @Test("关闭日无候选，两个可用窗口不能跨午休合成一个连续空档")
    func customWindows() throws {
        var settings = F.settings
        settings.availabilityWindows = [
            PlanPolicy.monday: [.init(start: F.start, end: F.lunch), .init(start: F.afternoon, end: F.end)],
            PlanPolicy.calendar.component(.weekday, from: tuesday): []
        ]
        let result = try plan([], settings: settings)
        let free = try lunch(on: monday)
        let morning = try #require(F.start.exactDate(on: monday))
        let closing = try #require(F.end.exactDate(on: monday))
        let first = DateInterval(start: morning, end: free.start)
        let next = DateInterval(start: free.end, end: closing)
        #expect(try result.slots(for: F.pending) == [first])
        #expect(try result.slots(for: F.pending, earliest: free.start) == [next])
        var longer = F.pending
        longer.estimatedMinutes = F.dailyMinutes - F.hour
        #expect(try result.slots(for: longer).isEmpty)
    }

    private func notice(on day: Date, at clock: PlanClock, minutes: Int = F.hour) throws -> String? {
        let change = DayTimelineTimeProposal(item: F.pending, targetDay: day, targetClock: clock,
                                             targetEstimatedMinutes: minutes, version: UUID())
        return try PlannerTimeConflicts.notice(for: change, items: [F.pending, study], preferences: .init(),
                                               catalog: nil, dependencies: [], omniEnabled: false)
    }

    @Test("首尾相接不冲突，同一任务重叠两段只提示一项")
    func halfOpenAndDeduplicated() throws {
        #expect(try notice(on: monday, at: F.lunch) == nil)
        #expect(try notice(on: tuesday, at: F.lunch) == nil)
        let both = try #require(try notice(on: monday, at: F.start, minutes: F.dailyMinutes))
        let next = try #require(try notice(on: tuesday, at: F.start))
        #expect(both.contains(F.onlyOne) && next.contains(F.onlyOne))
        #expect(!both.contains(study.title))
    }

    @Test("多段提案按任务去重，允许相邻，拒绝时段重叠")
    func multipleTargets() throws {
        let reading = PlanItem(title: F.reading, planned: monday, plannedClock: F.lunch, estimatedMinutes: F.hour)
        var draft = F.pending
        draft.estimatedMinutes = F.estimate
        let source = draft
        func count(_ intervals: [DateInterval]) throws -> Int {
            try PlannerTimeConflicts.count(for: intervals, source: source, version: UUID(),
                                           items: [source, study, reading], preferences: .init(), catalog: nil,
                                           dependencies: [], omniEnabled: false)
        }
        let parts = try #require(study.scheduleParts)
        let sameTask = try parts.map { try $0.interval() }
        let midday = try lunch(on: monday)
        let bothTasks = sameTask + [midday]
        #expect(try count([]) == .zero)
        #expect(try count(sameTask) == F.oneTask)
        #expect(try count(bothTasks) == F.twoTasks)
        let first = try #require(sameTask.first)
        let overlap = DateInterval(start: first.start, end: midday.end)
        #expect(throws: Problem.self) { try count([overlap, midday]) }
    }

    @Test("已有分段的任务禁止整项改期，即使直接提交原首段时间")
    func rejectWholeTaskMove() throws {
        let clocks: [PlanClock?] = [F.start, F.lunch, nil]
        for clock in clocks {
            let change = DayTimelineTimeProposal(item: study, targetDay: monday, targetClock: clock,
                                                 targetEstimatedMinutes: nil, version: UUID())
            #expect(throws: Problem.self) {
                try PlannerTimeConflicts.interval(for: change, catalog: nil, settings: F.settings)
            }
        }
    }
}
