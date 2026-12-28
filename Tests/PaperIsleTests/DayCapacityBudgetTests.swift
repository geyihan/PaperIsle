import Foundation
import Testing
@testable import PaperIsle

@Suite("工作时段内的每日预算与移动确认")
struct DayCapacityBudgetTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let title = "复习"
        static let hour = PlanClock.minutesPerHour, half = hour / 2
        static let windowMinutes = hour * 4, busyMinutes = hour * 2
        static let early = PlanClock(hour: 8, minute: .zero)
        static let nine = PlanClock(hour: 9, minute: .zero)
        static let open = PlanClock(hour: 9, minute: half)
        static let ten = PlanClock(hour: 10, minute: .zero)
        static let midMorning = PlanClock(hour: 10, minute: half)
        static let eleven = PlanClock(hour: 11, minute: .zero)
        static let lunch = PlanClock(hour: 11, minute: half)
        static let midLunch = PlanClock(hour: 12, minute: half)
        static let resume = PlanClock(hour: 13, minute: half)
        static let two = PlanClock(hour: 14, minute: .zero)
        static let midAfternoon = PlanClock(hour: 14, minute: half)
        static let close = PlanClock(hour: 15, minute: half)
        static let windows = [PlanAvailabilityWindow(start: open, end: lunch),
                              PlanAvailabilityWindow(start: resume, end: close)]
    }

    private let monday: Date
    private let days: [Date]

    init() throws {
        let start = try WeekPolicy.decode(Sample.monday)
        monday = start
        days = PlanFilter(scope: .week, focus: start).dates
        try #require(days.count == PlanPolicy.weekDays)
    }

    private func settings(_ windows: [PlanAvailabilityWindow] = Sample.windows) -> PlanCapacitySettings {
        var settings = PlanCapacitySettings()
        settings.availabilityWindows = Dictionary(uniqueKeysWithValues: days.map {
            (PlanPolicy.calendar.component(.weekday, from: $0), windows)
        })
        return settings
    }

    private func meeting(_ start: PlanClock, _ end: PlanClock, on day: Date, displayOnly: Bool = false) throws -> CalendarBusySpan {
        let from = try #require(start.exactDate(on: day))
        let to = try #require(end.exactDate(on: day))
        return CalendarBusySpan(start: from, end: to, isAllDay: false, displayOnly: displayOnly)
    }

    @Test("重叠会议只扣一次，跨午休只扣两端，展示日历和全天事件不扣时")
    func windowIntersections() throws {
        let tomorrow = try #require(days.dropFirst().first)
        let spans = [
            try meeting(Sample.nine, Sample.ten, on: monday),
            try meeting(Sample.open, Sample.midMorning, on: monday),
            try meeting(Sample.eleven, Sample.two, on: monday),
            try meeting(Sample.two, Sample.close, on: monday, displayOnly: true),
            CalendarBusySpan(start: monday, end: tomorrow, isAllDay: true)
        ]
        let result = DayCapacityEngine.summarize(days: [monday], items: [], catalog: nil,
                                                 settings: settings(), busy: spans)
        let row = try #require(result[monday])
        #expect(row.dailyWorkMinutes == Sample.windowMinutes)
        #expect(row.meetingMinutes == Sample.busyMinutes)
        #expect(row.availableMinutes == Sample.windowMinutes - Sample.busyMinutes)
    }

    @Test("时段长于每日上限时先限制预算，保留会议实际占用，可用时间最低为零")
    func dailyLimit() throws {
        var limited = settings()
        limited.dailyWorkMinutes = Sample.hour
        let span = try meeting(Sample.resume, Sample.close, on: monday)
        let result = DayCapacityEngine.summarize(days: [monday], items: [], catalog: nil,
                                                 settings: limited, busy: [span])
        let row = try #require(result[monday])
        #expect(row.dailyWorkMinutes == limited.dailyWorkMinutes)
        #expect(row.meetingMinutes == Sample.busyMinutes)
        #expect(row.availableMinutes == .zero)
    }

    @Test("未配置每周时段时仍按整日扣除工作时间以外的会议")
    func legacyBudget() throws {
        let legacy = PlanCapacitySettings()
        let early = try meeting(Sample.early, Sample.nine, on: monday)
        let result = DayCapacityEngine.summarize(days: [monday], items: [], catalog: nil,
                                                 settings: legacy, busy: [early])
        let row = try #require(result[monday])
        #expect(row.dailyWorkMinutes == legacy.dailyWorkMinutes)
        #expect(row.meetingMinutes == Sample.hour)
        #expect(row.availableMinutes == legacy.dailyWorkMinutes - Sample.hour)
    }

    @Test("半小时工作日与关闭日保留整周负荷，关闭日排入任务仍超限", arguments: PlanCapacitySettings.Mode.allCases)
    func weekWithClosedDay(_ mode: PlanCapacitySettings.Mode) throws {
        let sunday = try #require(days.last)
        var weekly = settings([.init(start: Sample.open, end: Sample.ten)])
        weekly.mode = mode
        weekly.availabilityWindows?[PlanPolicy.calendar.component(.weekday, from: sunday)] = []
        let items = [PlanItem(title: Sample.title, planned: sunday, estimatedMinutes: Sample.half)]
        let span = try meeting(Sample.open, Sample.ten, on: sunday)
        let result = DayCapacityEngine.summarize(days: days, items: items, catalog: nil, settings: weekly, busy: [span])
        let closed = try #require(result[sunday])
        #expect(closed.dailyWorkMinutes == .zero && closed.dailyCountLimit == .zero)
        #expect(closed.meetingMinutes == .zero && closed.availableMinutes == .zero)
        #expect(closed.isOverloaded)
        let load = WeekDashboardLoad(start: monday, capacities: result)
        let openLimit = mode == .count ? weekly.dailyCountLimit : Sample.half
        #expect(load.days.map(\.date) == days)
        #expect(load.limit == days.dropLast().count * openLimit)
        #expect(load.used == (mode == .count ? items.count : Sample.half))
        #expect(load.overloadedDays == items.count)
    }

    @Test("移动确认忽略午休内的等长改期，区分工作时段内的等长改期")
    func moveReview() throws {
        let target = try #require(days.dropFirst().first)
        let item = PlanItem(title: Sample.title, planned: monday, estimatedMinutes: Sample.half)
        func preview(_ inside: CalendarBusySpan, _ outside: CalendarBusySpan) throws -> MoveCapacity {
            try MoveCapacity(items: [item], changes: [item.id: target], settings: settings(),
                             busy: .init(status: .ready, spans: [inside, outside]))
        }
        let earlyLunch = try meeting(Sample.lunch, Sample.midLunch, on: target)
        let lateLunch = try meeting(Sample.midLunch, Sample.resume, on: target)
        let first = try meeting(Sample.resume, Sample.midAfternoon, on: target)
        let second = try meeting(Sample.midAfternoon, Sample.close, on: target)
        let original = try preview(first, earlyLunch)
        let outsideMoved = try preview(first, lateLunch)
        let insideMoved = try preview(second, earlyLunch)
        let day = try #require(original.days.first)
        #expect(day.remainingBefore == Sample.windowMinutes - Sample.hour)
        #expect(day.remainingAfter == Sample.windowMinutes - Sample.hour - Sample.half)
        #expect(original == outsideMoved)
        #expect(original.days.first?.after == insideMoved.days.first?.after)
        #expect(original != insideMoved)
    }
}
