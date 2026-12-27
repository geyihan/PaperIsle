import Foundation
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("周时间网格的日历忙碌投影")
struct WeekGridCalendarTests {
    private let monday: Date
    private let tuesday: Date
    private let color: PlaceRGB
    private let title = "仅合成的日程标题"

    init() throws {
        let start = try WeekPolicy.decode("2026-12-28")
        monday = start
        tuesday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: start))
        color = try #require(PlaceRGB("#336699"))
    }

    @Test("全天只作标记，不改变任务或占用工时，关闭和换日不复用旧标记")
    func allDay() throws {
        let span = CalendarBusySpan(start: monday, end: tuesday, isAllDay: true, title: title, color: color)
        let task = PlanItem(title: "本地任务", planned: monday)
        let data = DayTimelineLayout.build(date: monday, items: [task], catalog: nil, busy: [span])
        let day = try #require(WeekGridCalendar(date: monday, snapshot: data, enabled: true))
        #expect(day.summary == "全天 1")
        #expect(day.tint == color)
        #expect(day.slots.isEmpty)
        #expect(!day.label().contains(title))
        #expect(day.window().date == monday)
        #expect(day.window().minute == nil)
        #expect(data.untimedItems.map(\.id) == [task.id])
        #expect(CalendarBusyEngine.meetingMinutes(on: monday, spans: [span]) == .zero)
        #expect(WeekGridCalendar(date: monday, snapshot: data, enabled: false) == nil)
        #expect(WeekGridCalendar(date: tuesday, snapshot: data, enabled: true) == nil)
        let next = DayTimelineLayout.build(date: tuesday, items: [], catalog: nil, busy: [span])
        #expect(WeekGridCalendar(date: tuesday, snapshot: next, enabled: true) == nil)
    }

    @Test("跨午夜分日呈现起止时刻与颜色，点击按当天起始分钟筛选")
    func overnight() throws {
        let start = try #require(PlanClock(hour: 23, minute: 0).exactDate(on: monday))
        let end = try #require(PlanClock(hour: 0, minute: 30).exactDate(on: tuesday))
        let span = CalendarBusySpan(start: start, end: end, isAllDay: false, title: title, color: color)
        for (date, range, minute) in [(monday, "23:00–24:00", 23 * PlanClock.minutesPerHour),
                                      (tuesday, "00:00–00:30", 0)] {
            let data = DayTimelineLayout.build(date: date, items: [], catalog: nil, busy: [span])
            let day = try #require(WeekGridCalendar(date: date, snapshot: data, enabled: true))
            let slot = try #require(day.slots.first)
            #expect(day.summary == "日程 1")
            #expect(slot.time == range)
            #expect(slot.color == color)
            #expect(day.label(slot).contains(range))
            #expect(!day.label(slot).contains(title))
            #expect(day.window(slot).date == date)
            #expect(day.window(slot).minute == minute)
        }
    }

    @Test("重复时间和全天日程不重复扣减，全天入口能打开当天全部时段")
    func overlap() throws {
        let end = try #require(PlanClock(hour: 1, minute: 0).exactDate(on: monday))
        let timed = CalendarBusySpan(start: monday, end: end, isAllDay: false, color: color)
        let busy = [timed, timed, CalendarBusySpan(start: monday, end: tuesday, isAllDay: true)]
        let data = DayTimelineLayout.build(date: monday, items: [], catalog: nil, busy: busy)
        let day = try #require(WeekGridCalendar(date: monday, snapshot: data, enabled: true))
        #expect(day.allDayCount == 1)
        #expect(day.slots.count == 2)
        #expect(day.window().minute == nil)
        #expect(CalendarBusyEngine.meetingMinutes(on: monday, spans: busy) == PlanClock.minutesPerHour)
    }

    @Test("异常分钟数不形成可点击的时间块")
    func invalid() {
        for (start, end) in [(-1, 1), (0, 0), (2, 1), (0, PlanClock.minutesPerDay + 1)] {
            let block = DayTimelineMeetingBlock(id: "sample", title: title, startMinute: start, endMinute: end)
            #expect(WeekGridCalendar.Slot(block) == nil)
        }
    }

    @MainActor
    @Test("长标题、全天与定时日程共存时，网格遵守窄窗和宽窗边界")
    func gridBounds() throws {
        let dates = PlanFilter(scope: .week, focus: monday).dates
        let title = String(repeating: "长", count: PlanPolicy.maxTitle)
        let clock = PlanClock(hour: 9, minute: 0)
        let timed = PlanItem(title: title, status: .doing, planned: monday, plannedClock: clock)
        let untimed = PlanItem(title: title, planned: monday)
        let items = [timed, untimed]
        let days = dates.map { PlanDay(date: $0, items: $0 == monday ? items : []) }
        let start = try #require(clock.exactDate(on: monday))
        let spans = [CalendarBusySpan(start: monday, end: tuesday, isAllDay: true, color: color),
                     CalendarBusySpan(start: start, end: tuesday, isAllDay: false, color: color)]
        let snapshots = Dictionary(uniqueKeysWithValues: days.map {
            ($0.date, DayTimelineLayout.build(date: $0.date, items: $0.items, catalog: nil, busy: spans))
        })
        let access = GanttMove.Access(catalog: nil, items: items)
        let sizes = [PlannerLayout.min, PlannerLayout.max]
        for size in sizes {
            let grid = WeekTimeGridView(days: days, today: monday, allItems: items, snapshots: snapshots,
                settings: PlanCapacitySettings(), dayCapacities: [:], dragAccess: access,
                storeGeneration: UUID(), availableWidth: size.width, selectDay: { _ in }, edit: { _ in },
                toggle: { _ in }, focus: { _ in }, createAt: { _, _ in }, commitBlock: { _ in },
                fixedNow: start, calendarVisible: true, keyboardFocus: timed.id)
            let renderer = ImageRenderer(content: grid)
            renderer.proposedSize = ProposedViewSize(size)
            var bounds: CGSize?
            renderer.render { value, _ in bounds = value }
            let value = try #require(bounds)
            // Dividing a window into seven columns can round the sum by a single ULP.
            #expect(abs(value.width - size.width) <= size.width.ulp)
            #expect(abs(value.height - size.height) <= size.height.ulp)
        }
    }
}
