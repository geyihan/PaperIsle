import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("分段排期在工作负荷与甘特图中的逐日统计")
struct SchedulePartWorkloadTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let task = "整理分段材料", markdown = "分段校对", legacy = "旧版排期"
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let afternoon = PlanClock(hour: 14, minute: .zero)
        static let previous = 17, first = 27, second = 34, last = 19
        static let mondayMinutes = first + second
        static let estimate = 150, actual = 11, legacyMinutes = 24
        static let line = 1, single = 1
        static let settings = PlanCapacitySettings(dailyCountLimit: single, dailyWorkMinutes: PlanClock.minutesPerHour)
    }

    private typealias S = Sample
    private let prior: Date, monday: Date, tuesday: Date, wednesday: Date
    private let task: PlanItem

    init() throws {
        let calendar = PlanPolicy.calendar
        let start = try WeekPolicy.decode(S.monday)
        let previous = try #require(WeekPolicy.shift(start, by: WeekPolicy.prior))
        let gap = try #require(calendar.dateInterval(of: .day, for: start)).end
        let last = try #require(calendar.dateInterval(of: .day, for: gap)).end
        prior = previous
        monday = start
        tuesday = gap
        wednesday = last
        // 无截止日，甘特图只能凭后续分段把这项任务纳入本周。
        var item = PlanItem(title: S.task, estimatedMinutes: S.estimate, actualMinutes: S.actual)
        try item.setScheduleParts([
            .init(day: previous, clock: S.morning, minutes: S.previous),
            .init(day: start, clock: S.morning, minutes: S.first),
            .init(day: start, clock: S.afternoon, minutes: S.second),
            .init(day: last, clock: S.morning, minutes: S.last)
        ])
        task = item
    }

    private struct Snapshot {
        let analysis: WorkloadAnalysis
        let loads: [GanttWorkloadModel.DayLoad]

        init(_ items: [PlanItem], from start: Date, settings: PlanCapacitySettings) throws {
            let preferences = PlanPreferences(capacitySettings: settings)
            let filter = PlanFilter(focus: start)
            let scope = try WorkloadScope(items: items, catalog: nil, preferences: preferences, filter: filter)
            analysis = try WorkloadAnalysis(scope: scope, now: start, settings: settings)
            let period = try GanttPeriod(focus: start, zoom: .day, now: start)
            let projection = try GanttProjection.make(items: items, catalog: nil, preferences: preferences,
                                                      filter: filter, interval: period.interval, now: start)
            let listing = try GanttListing(period: period, projection: projection, selection: .init())
            loads = GanttWorkloadModel.compute(listing: listing, catalog: nil, settings: settings)
        }

        func check(_ date: Date, ids: Set<UUID>, minutes: Int, overloaded: Bool = false) throws {
            let day = try #require(analysis.days.first { $0.date == date })
            let rows = try analysis.results(day: date)
            #expect(day.planned == ids.count && rows.count == ids.count)
            #expect(Set(rows.map(\.id)) == ids)
            #expect(day.plannedMinutes == minutes && day.unestimatedCount == .zero)
            #expect(day.isOverloaded(mode: analysis.mode, countLimit: analysis.capacity) == overloaded)
            let load = try #require(loads.first { $0.date == date })
            #expect(load.count == ids.count && load.coveringTaskIDs == ids)
            #expect(load.minutes == minutes && load.unestimatedCount == .zero)
            #expect(load.isOverloaded(mode: analysis.mode) == overloaded)
        }
    }

    @Test("首段的兼容计划日只记一次，跨周后只汇总当天各段，不分摊剩余估时或已用分钟")
    func rollingWeek() throws {
        let previous = try Snapshot([task], from: prior, settings: S.settings)
        try previous.check(prior, ids: [task.id], minutes: S.previous)
        #expect(previous.analysis.counts[.overload] == .zero)

        let current = try Snapshot([task], from: monday, settings: S.settings)
        try current.check(monday, ids: [task.id], minutes: S.mondayMinutes, overloaded: true)
        try current.check(tuesday, ids: [], minutes: .zero)
        try current.check(wednesday, ids: [task.id], minutes: S.last)
        #expect(current.analysis.rows.map(\.id) == [task.id])
        #expect(current.analysis.counts[.overload] == S.single)
        #expect(try current.analysis.results(risk: .overload, day: monday, query: S.task).map(\.id) == [task.id])
        #expect(try current.analysis.results(day: monday, basis: .due).isEmpty)
        #expect(current.analysis.days.reduce(Int.zero) { $0 + $1.plannedMinutes } == S.mondayMinutes + S.last)
        #expect(current.loads.reduce(Int.zero) { $0 + $1.minutes } == S.mondayMinutes + S.last)
    }

    @Test("关闭日保留末段且按项数超限，开放日同一任务两段仅占一项")
    func closedDay() throws {
        var settings = S.settings
        settings.mode = .count
        settings.availabilityWindows = [PlanPolicy.calendar.component(.weekday, from: wednesday): []]
        let current = try Snapshot([task], from: monday, settings: settings)
        try current.check(monday, ids: [task.id], minutes: S.mondayMinutes)
        try current.check(wednesday, ids: [task.id], minutes: S.last, overloaded: true)
        let closed = try #require(current.loads.first { $0.date == wednesday })
        #expect(closed.dailyCountLimit == .zero && closed.availableMinutes == .zero)
        #expect(current.analysis.days.first { $0.date == wednesday }?.availableMinutes == .zero)
        #expect(current.analysis.counts[.overload] == S.single)
        #expect(try current.analysis.results(risk: .overload, day: wednesday).map(\.id) == [task.id])
    }

    @Test("无总估时的 Markdown 分段与普通计划同日时按任务计件，截止筛选独立")
    func mixedSchedules() throws {
        var note = PlanItem(title: S.markdown, origin: .markdown, due: wednesday,
                            key: .init(library: UUID(), document: UUID()),
                            markdown: .init(line: S.line, text: S.markdown, heading: nil))
        try note.setScheduleParts([
            .init(day: monday, clock: S.morning, minutes: S.first),
            .init(day: tuesday, clock: S.morning, minutes: S.second),
            .init(day: tuesday, clock: S.afternoon, minutes: S.last)
        ])
        let legacy = PlanItem(title: S.legacy, planned: tuesday, estimatedMinutes: S.legacyMinutes)
        let items = [note, legacy]
        var settings = S.settings
        settings.mode = .count
        let current = try Snapshot(items, from: monday, settings: settings)
        try current.check(monday, ids: [note.id], minutes: S.first)
        try current.check(tuesday, ids: [note.id, legacy.id],
                          minutes: S.second + S.last + S.legacyMinutes, overloaded: true)
        try current.check(wednesday, ids: [], minutes: .zero)
        #expect(current.analysis.counts[.overload] == items.count)
        #expect(try current.analysis.results(risk: .overload, day: tuesday, query: S.markdown).map(\.id) == [note.id])
        #expect(try current.analysis.results(day: tuesday, basis: .due).isEmpty)
        #expect(try current.analysis.results(day: wednesday, basis: .due).map(\.id) == [note.id])
    }
}
