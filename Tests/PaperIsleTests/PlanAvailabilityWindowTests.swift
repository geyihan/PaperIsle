import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("按星期设置可用时段")
struct PlanAvailabilityWindowTests {
    private enum Fixture {
        static let utc: Calendar = {
            var calendar = PlanPolicy.calendar
            calendar.timeZone = .gmt
            return calendar
        }()
        // 2001-01-01 00:00 UTC 在洛杉矶仍是周日。
        static let monday = Date(timeIntervalSinceReferenceDate: .zero)
        static let pacific = "America/Los_Angeles"
        static let sundayKey = 1, mondayKey = 2, saturdayKey = 7
        static let limit = 8
        static let one = 1
        static let block = PlanCapacitySettings.defaultBlock
        static let legacyRoute = "每日容量与工作时段"
        static let midnight = PlanClock(hour: .zero, minute: .zero)
        static let lastMinute = PlanClock(hour: PlanClock.maxHour, minute: PlanClock.maxMinute)
        static let morning = PlanAvailabilityWindow(start: .init(hour: 8, minute: 15),
                                                    end: .init(hour: 11, minute: 30))
        static let noon = PlanAvailabilityWindow(start: morning.end, end: .init(hour: 12, minute: .zero))
        static let evening = PlanAvailabilityWindow(start: .init(hour: 19, minute: .zero), end: lastMinute)
        static let legacy = Data("""
        {
            "mode": "按项数", "dailyCountLimit": 5, "dailyWorkMinutes": 360,
            "workdayStart": {"hour": 8, "minute": 15}, "workdayEnd": {"hour": 11, "minute": 30},
            "defaultBlockMinutes": 30, "includeUnavailableInWorkload": true
        }
        """.utf8)
    }
    private typealias F = Fixture

    @Test("旧配置缺少时段字段或覆盖表为空时，沿用原工作起止时间")
    func legacyDefaults() throws {
        var settings = try JSONDecoder().decode(PlanCapacitySettings.self, from: F.legacy)
        try settings.validate()
        #expect(settings.availabilityWindows == nil)
        #expect(settings.mode == .count)
        #expect(settings.includeUnavailableInWorkload)
        #expect(settings.windows(on: F.monday) == [F.morning])
        settings.availabilityWindows = [:]
        try settings.validate()
        #expect(settings.windows(on: F.monday, calendar: F.utc) == [F.morning])
    }

    @Test("编码往返保留休息日和自定义时段，未指定的星期继承工作时间")
    func roundTrip() throws {
        var settings = PlanCapacitySettings(workdayStart: F.morning.start, workdayEnd: F.morning.end)
        settings.availabilityWindows = [F.sundayKey: [], F.saturdayKey: [F.evening]]
        let data = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(PlanCapacitySettings.self, from: data)
        try restored.validate()
        #expect(restored == settings)
        let sunday = try #require(F.utc.date(byAdding: .day, value: -F.one, to: F.monday))
        let saturday = try #require(F.utc.date(byAdding: .day, value: -F.one, to: sunday))
        #expect(restored.windows(on: sunday, calendar: F.utc).isEmpty)
        #expect(restored.windows(on: saturday, calendar: F.utc) == [F.evening])
        #expect(restored.windows(on: F.monday, calendar: F.utc) == [F.morning])
    }

    @Test("仅编辑默认时段也会启用按时段扣减，再次编辑保留休息日和单日覆盖")
    func explicitDefault() throws {
        var settings = try JSONDecoder().decode(PlanCapacitySettings.self, from: F.legacy)
        settings.defaultAvailabilityWindow = F.morning
        #expect(settings.availabilityWindows == nil)
        settings.defaultAvailabilityWindow = F.evening
        let data = try JSONEncoder().encode(settings)
        var edited = try JSONDecoder().decode(PlanCapacitySettings.self, from: data)
        #expect(edited.availabilityWindows == [:])
        #expect(edited.windows(on: F.monday, calendar: F.utc) == [F.evening])
        edited.availabilityWindows = [F.sundayKey: [], F.saturdayKey: [F.evening]]
        edited.defaultAvailabilityWindow = F.morning
        #expect(edited.availabilityWindows == [F.sundayKey: [], F.saturdayKey: [F.evening]])
        #expect(edited.windows(on: F.monday, calendar: F.utc) == [F.morning])
        try edited.validate()
    }

    @Test("添加时段使用现有空档，末尾已满时可补前段，仅剩一分钟也不能越界")
    func suggestions() throws {
        typealias Window = PlanAvailabilityWindow
        let first = try #require(Window.suggestion(among: [F.morning], minutes: F.block))
        #expect(first.start == F.morning.end)
        #expect(first.end.totalMinutes - first.start.totalMinutes == F.block)
        let before = try #require(Window.suggestion(among: [F.evening], minutes: F.block))
        #expect(before.end == F.evening.start)
        let left = Window(start: F.midnight, end: F.morning.end)
        let right = Window(start: .init(hour: F.morning.end.hour, minute: F.morning.end.minute + F.one),
                           end: F.lastMinute)
        let gap = try #require(Window.suggestion(among: [right, left], minutes: F.block))
        #expect(gap == Window(start: left.end, end: right.start))
        #expect(Window.suggestion(among: [left, gap, right], minutes: F.block) == nil)
        #expect(Window.suggestion(among: [left, left], minutes: F.block) == nil)
        #expect(Window.suggestion(among: [F.morning], minutes: .max) == nil)
    }

    @MainActor @Test("新旧设置搜索词都能定位统一的可用时段面板")
    func preferencesSearch() {
        #expect(PlanCapacityPopover.heading == PlannerSettingsRoute.capacity.rawValue)
        for query in [PlanCapacityPopover.heading, F.legacyRoute] {
            #expect(PreferencesPage.matching(query) == [.planner])
        }
    }

    @Test("同一时刻按传入日历的本地星期取值，周首日不改变星期键")
    func calendarWeekday() throws {
        var settings = PlanCapacitySettings()
        settings.availabilityWindows = [F.sundayKey: [F.morning], F.mondayKey: [F.evening]]
        try settings.validate()
        var calendar = F.utc
        #expect(settings.windows(on: F.monday, calendar: calendar) == [F.evening])
        calendar.timeZone = try #require(TimeZone(identifier: F.pacific))
        #expect(settings.windows(on: F.monday, calendar: calendar) == [F.morning])
        calendar.firstWeekday = F.sundayKey
        #expect(settings.windows(on: F.monday, calendar: calendar) == [F.morning])
    }

    @Test("允许相邻和间隔，乱序输入按开始时刻返回，保留当天首尾边界")
    func orderedWindows() throws {
        let early = PlanAvailabilityWindow(start: F.midnight, end: F.morning.start)
        var settings = PlanCapacitySettings()
        settings.availabilityWindows = [F.mondayKey: [F.noon, F.evening, early, F.morning]]
        try settings.validate()
        let windows = settings.windows(on: F.monday, calendar: F.utc)
        #expect(windows == [early, F.morning, F.noon, F.evening])
    }

    @Test("每日上限独立计算，超限不截断或回退到默认时段")
    func dailyLimit() throws {
        #expect(PlanAvailabilityWindow.maxPerDay == F.limit)
        let full = (Int.zero..<F.limit).map { hour in
            PlanAvailabilityWindow(start: .init(hour: hour, minute: .zero),
                                   end: .init(hour: hour + F.one, minute: .zero))
        }
        var settings = PlanCapacitySettings()
        settings.availabilityWindows = [F.mondayKey: full, F.sundayKey: full]
        try settings.validate()
        #expect(settings.windows(on: F.monday, calendar: F.utc) == full)
        expectRejected(full + [F.evening])
    }

    @Test("星期键越界时，即使当天禁用也拒绝保存")
    func invalidWeekdays() {
        for key in [Int.min, F.sundayKey - F.one, F.saturdayKey + F.one, Int.max] {
            var settings = PlanCapacitySettings()
            settings.availabilityWindows = [key: []]
            #expect(throws: Problem.self) { try settings.validate() }
        }
    }

    @Test("重叠一分钟、包含、重复、零时长和跨天时段均使当日不可用")
    func invalidIntervals() {
        let beforeEnd = PlanClock(hour: F.morning.end.hour, minute: F.morning.end.minute - F.one)
        expectRejected([.init(start: beforeEnd, end: F.noon.end), F.morning])
        expectRejected([F.morning, .init(start: beforeEnd, end: F.morning.end)])
        expectRejected([F.noon, F.noon])
        expectRejected([.init(start: F.morning.start, end: F.morning.start)])
        expectRejected([.init(start: F.evening.start, end: F.midnight)])
    }

    @Test("先校验起止时钟再排序和换算分钟，避免极值溢出")
    func invalidClocks() {
        let invalid = [
            PlanClock(hour: -F.one, minute: .zero), PlanClock(hour: PlanClock.maxHour + F.one, minute: .zero),
            PlanClock(hour: F.noon.end.hour, minute: -F.one),
            PlanClock(hour: F.noon.end.hour, minute: PlanClock.minutesPerHour),
            PlanClock(hour: .min, minute: .zero), PlanClock(hour: .max, minute: .zero),
            PlanClock(hour: F.noon.end.hour, minute: .min), PlanClock(hour: F.noon.end.hour, minute: .max)
        ]
        for clock in invalid {
            expectRejected([F.evening, .init(start: clock, end: F.evening.start)])
            expectRejected([F.morning, .init(start: F.morning.end, end: clock)])
        }
    }

    @Test("计划日期范围包含首尾，越界及非有限日期不能取到默认时段")
    func invalidDays() {
        let settings = PlanCapacitySettings()
        let fallback = PlanAvailabilityWindow(start: settings.workdayStart, end: settings.workdayEnd)
        for day in [PlanPolicy.earliest, PlanPolicy.latest] {
            #expect(settings.windows(on: day, calendar: F.utc) == [fallback])
        }
        for day in [Date(timeIntervalSinceReferenceDate: .nan), Date(timeIntervalSinceReferenceDate: .infinity),
                    Date(timeIntervalSinceReferenceDate: -.infinity),
                    PlanPolicy.earliest.addingTimeInterval(-TimeInterval(F.one)),
                    PlanPolicy.latest.addingTimeInterval(TimeInterval(F.one))] {
            #expect(settings.windows(on: day, calendar: F.utc).isEmpty)
        }
    }

    private func expectRejected(_ windows: [PlanAvailabilityWindow]) {
        var settings = PlanCapacitySettings()
        settings.availabilityWindows = [F.mondayKey: windows]
        #expect(throws: Problem.self, "时段 \(windows)") { try settings.validate() }
        #expect(settings.windows(on: F.monday, calendar: F.utc).isEmpty, "时段 \(windows)")
    }
}
