import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("任务分段在日时间轴与周网格中的投影")
struct SchedulePartGridTests {
    private enum Sample {
        static let date = "2026-12-28"
        static let first = PlanClock(hour: 9, minute: .zero)
        static let gap = PlanClock(hour: 9, minute: 30)
        static let second = PlanClock(hour: 10, minute: .zero)
        static let evening = PlanClock(hour: 18, minute: .zero)
        static let late = PlanClock(hour: PlanClock.maxHour, minute: 45)
        static let midnight = PlanClock(hour: .zero, minute: .zero)
        static let firstMinutes = 30, secondMinutes = 45, eveningMinutes = 60
        static let shortMinutes = 5
    }

    private let first: PlanSchedulePart
    private let second: PlanSchedulePart
    private let evening: PlanSchedulePart
    private let item: PlanItem

    init() throws {
        let monday = try WeekPolicy.decode(Sample.date)
        let tuesday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: monday))
        first = .init(day: monday, clock: Sample.first, minutes: Sample.firstMinutes)
        second = .init(day: monday, clock: Sample.second, minutes: Sample.secondMinutes)
        evening = .init(day: tuesday, clock: Sample.evening, minutes: Sample.eveningMinutes)
        var task = PlanItem(title: "课程练习", estimatedMinutes: first.minutes + second.minutes + evening.minutes)
        try task.setScheduleParts([first, second, evening])
        item = task
    }

    @Test("按日只绘制当天各段，首段镜像不重复，未排的日期没有占位")
    func dailyBlocks() throws {
        func layout(_ date: Date) -> DayTimelineSnapshot {
            DayTimelineLayout.build(date: date, items: [item], catalog: nil)
        }
        let monday = layout(first.day)
        let tuesday = layout(evening.day)
        let repeated = DayTimelineLayout.build(date: first.day, items: [item, item], catalog: nil)
        #expect(repeated.timedBlocks == monday.timedBlocks)
        let freeDay = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: evening.day))
        let empty = layout(freeDay)
        #expect(empty.timedBlocks.isEmpty && empty.untimedItems.isEmpty)
        #expect(monday.untimedItems.isEmpty && tuesday.untimedItems.isEmpty)
        #expect(monday.timedBlocks.map(\.id) == [first.id, second.id])
        #expect(tuesday.timedBlocks.map(\.id) == [evening.id])
        let blocks = monday.timedBlocks + tuesday.timedBlocks
        let parts = [first, second, evening]
        #expect(blocks.map(\.startClock) == parts.map(\.clock))
        #expect(blocks.map(\.durationMinutes) == parts.map(\.minutes))
        #expect(blocks.allSatisfy { $0.item == item && $0.columnCount == 1 })
        #expect(blocks.compactMap { $0.part?.number } == [1, 2, 3])
        #expect(blocks.map(\.showsCalendarAction) == [true, false, false])
        #expect(Set(blocks.map(\.gridID)).count == parts.count)
    }

    @Test("五分钟短段保持实际高度，紧邻的下一段不被覆盖")
    func shortPart() throws {
        let shortPart = PlanSchedulePart(day: first.day, clock: Sample.first, minutes: Sample.shortMinutes)
        let followingClock = PlanClock(hour: Sample.first.hour, minute: Sample.shortMinutes)
        let next = PlanSchedulePart(day: first.day, clock: followingClock, minutes: Sample.firstMinutes)
        var task = item
        task.actualMinutes = Sample.eveningMinutes
        try task.setScheduleParts([shortPart, next])
        let page = DayTimelineLayout.build(date: first.day, items: [task], catalog: nil)
        let short = try #require(page.timedBlocks.first { $0.id == shortPart.id })
        let following = try #require(page.timedBlocks.first { $0.id == next.id })
        let hourHeight = CGFloat(PlanClock.minutesPerHour)
        #expect(DayTimelineLayout.blockHeight(for: short, hourHeight: hourHeight) == CGFloat(Sample.shortMinutes))
        #expect(short.endMinute == following.startMinute)
        #expect(following.durationMinutes == next.minutes)
        #expect(short.columnCount == 1 && following.columnCount == 1)
    }

    @Test("键盘按原任务定位当天首段，各段均拒绝整项调整快捷键")
    func keyboard() throws {
        let version = UUID()
        for day in [first.day, evening.day] {
            let page = DayTimelineLayout.build(date: day, items: [item], catalog: nil)
            let firstVisible = try #require(page.timedBlocks.first)
            #expect(TimelineVisibleTasks.ids(page, limit: nil) == [item.id])
            #expect(page.firstGridID(for: item.id) == firstVisible.gridID)
            for block in page.timedBlocks {
                for step in TimelineStep.allCases {
                    #expect(step.proposal(for: block, day: day, version: version) == nil)
                }
            }
        }
    }

    @Test("前一日的末段和次日的首段只占各自的日期，一段正好截止于午夜")
    func midnight() throws {
        let late = PlanSchedulePart(day: first.day, clock: Sample.late,
                                    minutes: PlanClock.minutesPerDay - Sample.late.totalMinutes)
        let next = PlanSchedulePart(day: evening.day, clock: Sample.midnight, minutes: Sample.firstMinutes)
        var task = item
        try task.setScheduleParts([late, next])
        let firstDay = DayTimelineLayout.build(date: first.day, items: [task], catalog: nil)
        let nextDay = DayTimelineLayout.build(date: evening.day, items: [task], catalog: nil)
        #expect(firstDay.timedBlocks.map(\.endMinute) == [PlanClock.minutesPerDay])
        #expect(nextDay.timedBlocks.map(\.startMinute) == [.zero])
        #expect(firstDay.timedBlocks.first?.timeRangeLabel.hasSuffix(late.endLabel) == true)
    }

    @Test("异常分段不能触发首段镜像回退或绘制重复标识")
    func invalidParts() {
        var task = item
        var malformed = first
        malformed.clock = PlanClock(hour: .max, minute: .max)
        task.scheduleParts = [malformed]
        let empty = DayTimelineLayout.build(date: first.day, items: [task], catalog: nil)
        #expect(empty.timedBlocks.isEmpty && empty.untimedItems.isEmpty)
        task.scheduleParts = [first, first, second]
        let page = DayTimelineLayout.build(date: first.day, items: [task], catalog: nil)
        #expect(page.timedBlocks.map(\.id) == [first.id, second.id])
    }

    @Test("与分段标识相同的普通任务独立显示，周网格预览只占用具体时段")
    func identitiesAndPreview() throws {
        let other = PlanItem(id: second.id, title: "校对", planned: first.day, plannedClock: Sample.second,
                             estimatedMinutes: Sample.firstMinutes)
        let both = DayTimelineLayout.build(date: first.day, items: [item, other], catalog: nil)
        #expect(Set(both.timedBlocks.map(\.gridID)).count == 3)
        #expect(TimelineVisibleTasks.ids(both, limit: nil) == [item.id, other.id])

        let scheduled = DayTimelineLayout.build(date: first.day, items: [item], catalog: nil)
        func warning(at clock: PlanClock) throws -> WeekGridDrop.Warning? {
            let slot = try WeekGridDrop(item: other, day: first.day, minute: clock.totalMinutes,
                                        catalog: nil, settings: .init())
            return slot.warning(for: other, snapshot: scheduled, calendarVisible: false)
        }
        #expect(try warning(at: Sample.gap) == nil)
        #expect(try warning(at: Sample.second) == .task)
    }

    @Test("仅标记实际重叠和超期的段，首尾相接与恰好准时不告警")
    func conflicts() throws {
        let a = try first.interval()
        let b = try second.interval()
        var timed = item
        timed.due = a.end
        let gap = CalendarBusySpan(start: a.end, end: b.start, isAllDay: false, title: "空档会议")
        let busy = CalendarBusySpan(start: b.start, end: b.end, isAllDay: false, title: "讨论")
        let page = DayTimelineLayout.build(date: first.day, items: [timed], catalog: nil, busy: [gap, busy])
        #expect(page.timedBlocks.map(\.exceedsDue) == [false, true])
        #expect(page.timedBlocks.map(\.overlappingMeetings) == [[], ["讨论"]])
    }

    @Test("来自周网格或待排栏的整项拖动不能覆盖已分段任务")
    func rejectWholeTaskMove() {
        let version = UUID(), grid = UUID(), rail = UUID()
        #expect(throws: Problem.self) {
            try WeekGridDrop(item: item, day: first.day, minute: Sample.evening.totalMinutes,
                             catalog: nil, settings: .init())
        }
        for fromRail in [false, true] {
            let payload = PlanDragPayload(sessionID: fromRail ? rail : grid, storeGeneration: version,
                                          taskID: item.id, fromBacklog: fromRail)
            let drop = WeekGridDrop.Receipt(gridSession: grid, payload: payload, day: first.day,
                                            minute: Sample.evening.totalMinutes, zone: .current)
            #expect(throws: Problem.self) {
                try WeekGridDrop.resolve(drop, gridSession: grid, backlogSession: rail, backlogItems: [item],
                                         visibleTasks: [item.id], visibleDates: [first.day], items: [item],
                                         version: version, access: .init(catalog: nil, items: [item]),
                                         catalog: nil, settings: .init())
            }
        }
    }
}
