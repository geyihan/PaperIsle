import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("批量顺延的目标日容量")
struct MoveCapacityTests {
    private enum Sample {
        static let start = "2026-12-28"
        static let tomorrow = 1, dayAfter = 2
        static let hour = PlanClock.minutesPerHour
        static let lesson = hour / 2, practice = hour, budget = hour * 3
        static let meeting = 9, overlap = 10, finish = 11, display = 12
        static let incomplete: [CalendarBusyFeed.Status] = [.partial, .denied, .missing, .interrupted]
    }

    private func day(_ offset: Int = .zero) throws -> Date {
        let start = try WeekPolicy.decode(Sample.start)
        return try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: start))
    }

    @Test("同批移出和移入按最终日期计算，截止当天可排，超过截止单独标记")
    func simultaneousMoves() throws {
        let source = try day(), first = try day(Sample.tomorrow), second = try day(Sample.dayAfter)
        let reading = PlanItem(title: "预习", planned: source, due: first, estimatedMinutes: Sample.lesson)
        let practice = PlanItem(title: "随堂练习", status: .doing, planned: first, due: first,
                                estimatedMinutes: Sample.practice)
        let done = PlanItem(title: "复习", status: .done, planned: first, completed: first,
                            estimatedMinutes: Sample.practice)
        let settings = PlanCapacitySettings(dailyWorkMinutes: Sample.budget)
        let result = try MoveCapacity(items: [practice, done, reading], changes: [practice.id: second, reading.id: first],
                                      settings: settings)
        #expect(result.days.map(\.date) == [first, second])
        let a = try #require(result.days.first)
        let b = try #require(result.days.last)
        #expect(a.incoming == 1 && b.incoming == 1)
        #expect(a.remainingBefore == Sample.budget - Sample.practice)
        #expect(a.remainingAfter == Sample.budget - Sample.lesson)
        #expect(b.remainingBefore == Sample.budget)
        #expect(b.remainingAfter == Sample.budget - Sample.practice)
        #expect(a.conflicts == 0 && b.conflicts == 1 && result.conflictCount == 1)
    }

    @Test("重叠日程只扣一次，展示日历和全天事件不扣时，未估时单列")
    func hourlyOverload() throws {
        let source = try day(), target = try day(Sample.tomorrow)
        func time(_ hour: Int, _ minute: Int = .zero) throws -> Date {
            try #require(PlanPolicy.calendar.date(bySettingHour: hour, minute: minute, second: .zero, of: target))
        }
        let events = [
            CalendarBusySpan(start: try time(Sample.meeting), end: try time(Sample.overlap, Sample.lesson), isAllDay: false),
            CalendarBusySpan(start: try time(Sample.overlap), end: try time(Sample.finish), isAllDay: false),
            CalendarBusySpan(start: try time(Sample.finish), end: try time(Sample.display), isAllDay: false, displayOnly: true),
            CalendarBusySpan(start: target, end: try day(Sample.dayAfter), isAllDay: true)
        ]
        let existing = PlanItem(title: "听力", planned: target, estimatedMinutes: Sample.lesson)
        let writing = PlanItem(title: "写作", planned: source, estimatedMinutes: Sample.practice)
        let other = PlanItem(title: "补充笔记", planned: source)
        let result = try MoveCapacity(items: [existing, writing, other], changes: [other.id: target, writing.id: target],
                                      settings: .init(dailyWorkMinutes: Sample.budget), busy: .init(status: .ready, spans: events))
        let row = try #require(result.days.first)
        #expect(row.before.meetingMinutes == Sample.hour * (Sample.finish - Sample.meeting))
        #expect(row.remainingBefore == Sample.hour - Sample.lesson)
        #expect(row.after.scheduledMinutes == Sample.lesson + Sample.practice)
        #expect(row.after.unestimatedCount == 1)
        #expect(row.after.isOverloaded && row.remainingAfter == 0)
    }

    @Test("日历读取不完整时按小时不宣称空闲，按项仍计算上限", arguments: Sample.incomplete)
    func unavailableCalendar(_ status: CalendarBusyFeed.Status) throws {
        let source = try day(), target = try day(Sample.tomorrow)
        let items = [PlanItem(title: "练习", planned: source), PlanItem(title: "复习", planned: source)]
        let changes = Dictionary(uniqueKeysWithValues: items.map { ($0.id, target) })
        let busy = CalendarBusyFeed.Result(status: status)
        let hours = try MoveCapacity(items: items, changes: changes, busy: busy)
        let hourly = try #require(hours.days.first)
        #expect(hours.status == status)
        #expect(hourly.remainingBefore == nil && hourly.remainingAfter == nil)

        let limit = WorkloadPolicy.capacityRange.lowerBound
        let byCount = try MoveCapacity(items: items, changes: changes, settings: .init(mode: .count, dailyCountLimit: limit),
                                       busy: busy)
        let count = try #require(byCount.days.first)
        #expect(count.remainingBefore == limit && count.remainingAfter == 0)
        #expect(count.after.scheduledCount == items.count && count.after.isOverloaded)
    }

    @Test("确认区分等长会议的时间变化，忽略事件标题和重复占用")
    func compareReviews() throws {
        let source = try day(), target = try day(Sample.tomorrow)
        let item = PlanItem(title: "阅读", planned: source, estimatedMinutes: Sample.lesson)
        func event(_ startHour: Int, _ endHour: Int, title: String) throws -> CalendarBusySpan {
            let calendar = PlanPolicy.calendar
            let start = try #require(calendar.date(byAdding: .hour, value: startHour, to: target))
            let end = try #require(calendar.date(byAdding: .hour, value: endHour, to: target))
            return CalendarBusySpan(start: start, end: end, isAllDay: false, title: title)
        }
        func preview(_ spans: [CalendarBusySpan]) throws -> MoveCapacity {
            try MoveCapacity(items: [item], changes: [item.id: target], busy: .init(status: .ready, spans: spans))
        }
        let original = try event(Sample.meeting, Sample.overlap, title: "原会议")
        let renamed = try event(Sample.meeting, Sample.overlap, title: "已改名")
        let moved = try event(Sample.overlap, Sample.finish, title: "已改期")
        let first = try preview([original])
        let repeated = try preview([renamed, renamed])
        let second = try preview([moved])
        #expect(first == repeated)
        #expect(first.days.first?.after == second.days.first?.after)
        #expect(first != second)
    }

    @Test("跨日父子任务只计子项，等待前置的任务沿用负荷设置", arguments: [false, true])
    func rollupAndAvailability(_ includeBlocked: Bool) throws {
        let source = try day(), target = try day(Sample.tomorrow)
        let course = PlanItem(title: "课程", planned: target, estimatedMinutes: Sample.budget)
        let lesson = PlanItem(title: "章节", planned: source, localParentID: course.id, estimatedMinutes: Sample.lesson)
        let quiz = PlanItem(title: "测验", planned: target, estimatedMinutes: Sample.practice)
        let edge = PlanDependency(predecessorID: lesson.id, successorID: quiz.id)
        let result = try MoveCapacity(items: [course, lesson, quiz], changes: [lesson.id: target], dependencies: [edge],
                                      settings: .init(includeUnavailableInWorkload: includeBlocked))
        let row = try #require(result.days.first)
        let existing = includeBlocked ? Sample.practice : .zero
        #expect(row.before.scheduledMinutes == existing)
        #expect(row.after.scheduledMinutes == existing + Sample.lesson)
    }

    @Test("空变更、未知任务、重复标识、无效日期和超过一周的目标范围均拒绝预览")
    func invalidSelection() throws {
        let source = try day(), target = try day(Sample.tomorrow)
        let outside = try day(Sample.tomorrow + PlanPolicy.weekDays)
        let a = PlanItem(title: "整理", planned: source), b = PlanItem(title: "复习", planned: source)
        let invalid: [[UUID: Date]] = [
            [:], [UUID(): target], [a.id: .distantPast], [a.id: target, b.id: outside]
        ]
        for changes in invalid {
            #expect(throws: Problem.self) { try MoveCapacity(items: [a, b], changes: changes) }
        }
        #expect(throws: Problem.self) { try MoveCapacity(items: [a, a], changes: [a.id: target]) }
        let closed = PlanItem(title: "已完成", status: .done, planned: source, completed: source)
        #expect(throws: Problem.self) { try MoveCapacity(items: [closed], changes: [closed.id: target]) }
    }
}
