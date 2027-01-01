import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划、看板和四象限的可见负载")
struct PlannerVisibleCapacityTests {
    private typealias Load = PlannerVisibleCapacity
    private enum Sample {
        static let monday = "2026-12-28", task = "复习材料", remote = "study"
        static let zones = ["Pacific/Kiritimati", "Pacific/Honolulu"]
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let later = PlanClock(hour: 10, minute: .zero)
        static let hour = PlanClock.minutesPerHour, half = hour / 2
        static let single = 1, pair = 2
        static let calendarID = "practice", color = "#216394"
        static let settings = PlanCapacitySettings(dailyCountLimit: single, dailyWorkMinutes: hour)
    }

    private typealias S = Sample
    private let monday: Date, tuesday: Date, wednesday: Date
    private let day: DateInterval, week: DateInterval

    init() throws {
        let calendar = PlanPolicy.calendar
        let start = try WeekPolicy.decode(S.monday)
        let today = try #require(calendar.dateInterval(of: .day, for: start))
        monday = start
        tuesday = today.end
        wednesday = try #require(calendar.dateInterval(of: .day, for: today.end)).end
        day = today
        week = try #require(calendar.dateInterval(of: .weekOfYear, for: start))
    }

    private func capacity(_ rows: [PlanItem], in range: DateInterval, all: [PlanItem]? = nil,
                          catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [],
                          settings: PlanCapacitySettings = S.settings) throws -> Load {
        try #require(try Load.load(interval: range, visible: rows, allItems: all ?? rows,
                                   catalog: catalog, dependencies: dependencies, settings: settings,
                                   calendarEnabled: false))
    }

    @Test("优先使用当前日期游标，月负载排除相邻月份，未排期和已完成不借用今天的容量")
    func periodSelection() throws {
        var period = TaskBoardPeriod(unit: .month, focus: monday)
        let range = try #require(Load.interval(for: period))
        #expect(range == PlanPolicy.calendar.dateInterval(of: .month, for: monday))
        #expect(try Load.interval(period: period, horizon: .noDate, today: monday) == range)
        let result = try capacity([], in: range)
        #expect(result.days.first?.date == range.start)
        #expect(result.days.count == PlanPolicy.calendar.dateComponents([.day], from: range.start, to: range.end).day)
        for subset in TaskBoardPeriod.Subset.allCases {
            period.subset = subset
            let expected = subset == .period || subset == .doing
            #expect((Load.interval(for: period) != nil) == expected)
        }
        for horizon in [PlanQuadrantHorizon.allActive, .noDate] {
            #expect(try Load.interval(period: nil, horizon: horizon, today: monday) == nil)
        }
        let noon = try #require(S.later.exactDate(on: monday))
        #expect(try Load.interval(period: nil, horizon: .today, today: noon) == day)
        #expect(try Load.interval(period: nil, horizon: .nextSevenDays, today: noon) == week)
        #expect(try Load.interval(period: nil, horizon: .currentWeek, today: tuesday) == week)
        period.focus = .distantFuture
        #expect(Load.interval(for: period) == nil)
        #expect(throws: Problem.self) { try Load.interval(period: period, horizon: .today, today: monday) }
    }

    @Test("同日多段只占一项，跨日分别预留，仅有截止、实际投入或已完成的任务不占用")
    func partsAndScope() throws {
        var split = PlanItem(title: S.task, estimatedMinutes: S.hour * S.pair)
        try split.setScheduleParts([
            .init(day: monday, clock: S.morning, minutes: S.half),
            .init(day: monday, clock: S.later, minutes: S.half),
            .init(day: wednesday, clock: S.morning, minutes: S.half)
        ])
        let unknown = PlanItem(title: S.task, planned: monday)
        let rows = [split, unknown, PlanItem(title: S.task, due: tuesday, estimatedMinutes: S.hour),
                    PlanItem(title: S.task, actualMinutes: S.hour),
                    PlanItem(title: S.task, status: .done, planned: monday, completed: monday, estimatedMinutes: S.hour)]
        let hidden = PlanItem(title: S.task, planned: monday, estimatedMinutes: S.hour)
        let result = try capacity(rows, in: week, all: rows + [hidden])
        #expect(result.scheduledMinutes == S.hour + S.half)
        #expect(result.scheduledCount == S.pair + S.single && result.unestimatedCount == S.single)
        #expect(result.availableMinutes == S.hour * PlanPolicy.weekDays)
        #expect(result.days.first?.scheduledCount == S.pair && result.overloadedDays == .zero)
        #expect(try capacity(rows, in: day).scheduledMinutes == S.hour)
        var counts = S.settings
        counts.mode = .count
        let counted = try capacity(rows, in: week, settings: counts)
        #expect(counted.mode == .count && counted.countLimit == PlanPolicy.weekDays)
        #expect(counted.scheduledCount < counted.countLimit && counted.overloadedDays == S.single)
        #expect(counted.days.first?.isOverloaded == true)
    }

    @Test("跨时区分段同时保护显示日期和原始时刻，其他日期的负载不受影响")
    func reviewFloatingReservations() throws {
        var task = PlanItem(title: S.task)
        let part = PlanSchedulePart(day: monday, clock: S.morning, minutes: S.half)
        try task.setScheduleParts([part, .init(day: monday, clock: S.later, minutes: S.half)])
        #expect(!Load.needsReview([task], in: day))
        var other = PlanPolicy.calendar
        other.timeZone = try #require(S.zones.compactMap { TimeZone(identifier: $0) }
            .first { !part.uses($0) })
        let displayed = try #require(part.displayDay(in: other))
        let floating = try #require(other.dateInterval(of: .day, for: displayed))
        let absolute = try #require(other.dateInterval(of: .day, for: monday))
        let later = try #require(other.dateInterval(of: .day, for: wednesday))
        #expect(Load.needsReview([task], in: floating, calendar: other))
        #expect(Load.needsReview([task], in: absolute, calendar: other))
        #expect(!Load.needsReview([task], in: later, calendar: other))
    }

    @Test("上级与独立预留的子任务不重复，隐藏项仍参与依赖校验")
    func parentAndDependencies() throws {
        let parent = PlanItem(title: S.task, planned: monday, estimatedMinutes: S.hour)
        let child = PlanItem(title: S.task, planned: monday, localParentID: parent.id, estimatedMinutes: S.half)
        let all = [parent, child]
        #expect(try capacity(all, in: day).scheduledMinutes == S.half)
        #expect(try capacity([parent], in: day, all: all).scheduledCount == .zero)
        let waiting = PlanItem(title: S.task, planned: monday, estimatedMinutes: S.hour)
        let dependencies = [PlanDependency(predecessorID: child.id, successorID: waiting.id)]
        let blocked = try capacity([waiting], in: day, all: all + [waiting], dependencies: dependencies)
        #expect(blocked.scheduledCount == .zero)
        var settings = S.settings
        settings.includeUnavailableInWorkload = true
        let included = try capacity([waiting], in: day, all: all + [waiting],
                                    dependencies: dependencies, settings: settings)
        #expect(included.scheduledMinutes == S.hour)
    }

    @Test("本机估时优先，外部任务失去来源时不能沿用旧的可见集合")
    func remoteEstimates() throws {
        var item = ActionFixture.item(S.remote)
        item.planned = monday
        var catalog = ActionFixture.catalog([item])
        catalog.taskMeta?[S.remote] = .init(estimatedMinutes: S.hour)
        #expect(try capacity([item], in: day, catalog: catalog).scheduledMinutes == S.hour)
        item.estimatedMinutes = S.half
        #expect(try capacity([item], in: day, catalog: catalog).scheduledMinutes == S.half)
        #expect(throws: Problem.self) { try capacity([item], in: day) }
    }

    private func access(readable: Bool = true) throws -> Load.CalendarAccess {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: CalendarBusyFeed.preference)
        defaults.set([S.calendarID: S.color], forKey: CalendarBusyFeed.selectionKey)
        return .init(configuration: CalendarBusyFeed.settings(in: defaults), readable: readable, mirrorRevision: UUID())
    }

    @Test("开关关闭、权限拒绝和无日期时完全不读日历，权限变化后丢弃已读占用")
    func privacy() throws {
        let first = try access(), denied = try access(readable: false)
        var reads = Int.zero, checks = Int.zero
        func load(_ range: DateInterval?, enabled: Bool, readable: Bool) throws -> Load? {
            try Load.load(interval: range, visible: [], allItems: [], catalog: nil, dependencies: [],
                          settings: S.settings, calendarEnabled: enabled, access: {
                checks += S.single
                return readable && reads == .zero ? first : denied
            }, query: { range in
                reads += S.single
                return .init(status: .ready, spans: [.init(start: range.start, end: range.end, isAllDay: false)])
            })
        }
        #expect(try load(nil, enabled: true, readable: true) == nil)
        #expect(try load(day, enabled: false, readable: true)?.warning == nil)
        #expect(checks == .zero && reads == .zero)
        #expect(try load(day, enabled: true, readable: false)?.warning == CalendarBusyFeed.Status.denied.warning)
        #expect(reads == .zero)
        let revoked = try #require(try load(day, enabled: true, readable: true))
        #expect(reads == S.single && revoked.warning == CalendarBusyFeed.Status.denied.warning)
        #expect(revoked.availableMinutes == S.hour && revoked.days.first?.meetingMinutes == .zero)
    }

    @Test("部分日历可用时合并重叠忙碌时段，零可用仍有任务会提示超载，越界占用降级")
    func calendarData() throws {
        let authorization = try access()
        let task = PlanItem(title: S.task, planned: monday)
        let start = try #require(S.morning.exactDate(on: monday))
        let end = try #require(S.later.exactDate(on: monday))
        let span = CalendarBusySpan(start: start, end: end, isAllDay: false)
        func summary(_ spans: [CalendarBusySpan]) throws -> Load {
            try #require(try Load.load(interval: day, visible: [task], allItems: [task], catalog: nil,
                                       dependencies: [], settings: S.settings, calendarEnabled: true,
                                       access: { authorization }, query: { _ in .init(status: .partial, spans: spans) }))
        }
        let partial = try summary([span, span])
        #expect(partial.warning == CalendarBusyFeed.Status.partial.warning)
        #expect(partial.days.first?.meetingMinutes == S.hour && partial.availableMinutes == .zero)
        #expect(partial.overloadedDays == S.single && partial.unestimatedCount == S.single)
        let invalid = try summary([.init(start: monday, end: wednesday, isAllDay: false)])
        #expect(invalid.warning == CalendarBusyFeed.Status.interrupted.warning && invalid.availableMinutes == S.hour)
    }

    @Test("日历快照校验模式、重复日期和上下限，拒绝异常范围、过期任务和伪造估时")
    func invalidData() throws {
        let valid = try capacity([], in: day)
        let first = try #require(valid.days.first)
        var countSettings = S.settings
        countSettings.mode = .count
        let different = try capacity([], in: DateInterval(start: tuesday, end: wednesday), settings: countSettings)
        let huge = DayCapacitySummary(date: monday, mode: .hours, dailyWorkMinutes: S.hour, meetingMinutes: .zero,
            availableMinutes: S.hour, scheduledMinutes: .max, unestimatedCount: .zero, scheduledCount: .max,
            dailyCountLimit: S.single)
        for rows in [[], [first, first], valid.days + different.days, [huge]] {
            #expect(throws: Problem.self) { try Load(days: rows) }
        }
        let beyond = try #require(PlanPolicy.calendar.date(byAdding: .day, value: PlanPolicy.maxGrid + S.single, to: monday))
        let midday = try #require(S.morning.exactDate(on: monday))
        for range in [DateInterval(start: monday, duration: .zero), DateInterval(start: monday, end: beyond),
                      DateInterval(start: monday, end: midday)] {
            #expect(throws: Problem.self) { try capacity([], in: range) }
        }
        var row = PlanItem(title: S.task, planned: monday)
        let old = row
        row.estimatedMinutes = S.hour
        #expect(throws: Problem.self) { try capacity([row], in: day, all: [old]) }
        #expect(throws: Problem.self) { try capacity([row, row], in: day) }
        row.estimatedMinutes = .max
        #expect(throws: Problem.self) { try capacity([row], in: day) }
    }
}
