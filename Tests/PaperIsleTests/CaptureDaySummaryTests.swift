import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("菜单栏今日摘要")
struct CaptureDaySummaryTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let early = PlanClock(hour: 9, minute: .zero)
        static let now = PlanClock(hour: 10, minute: .zero)
        static let late = PlanClock(hour: 11, minute: .zero)
        static let title = "阅读资料", hidden = "范围外的任务", remote = "meeting"
        static let hour = PlanClock.minutesPerHour, half = hour / 2
        static let today = PlanCapacitySettings(dailyCountLimit: 1, dailyWorkMinutes: hour)
        static let color = "#216394", calendar = "practice"
        static let empty = "今天没有后续定时任务", noCalendar = "日历未计入"
        static let noTime = "余 0m / 1h", noTask = "余 1h / 1h"
        static let halfTime = "余 30m / 1h", unestimated = "1 项未估时"
        static let occupied = "余 0m / 0m", deducted = "已扣日历 1h"
        static let separator = " "
        static let tooMany = "超出 1 项 / 1 项"
        static let focus = "已暂停 01:00", idle = "未开启专注"
    }
    private typealias S = Sample
    private let today: Date
    private let now: Date
    private let tomorrow: Date

    init() throws {
        let day = try WeekPolicy.decode(S.monday)
        today = day
        now = try #require(S.now.exactDate(on: day))
        tomorrow = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: day)).end
    }

    private func read(_ items: [PlanItem], catalog: OmniCatalog? = nil, scope: PlanWorkScope = .init(),
                      dependencies: [PlanDependency] = [], settings: PlanCapacitySettings = S.today,
                      enabled: Bool = false, readable: Bool = false,
                      query: (DateInterval) -> CalendarBusyFeed.Result = { _ in
                          Issue.record("未授权时不应读取日历")
                          return .init(status: .denied)
                      }) throws -> CaptureDaySummary.Reading {
        var preferences = PlanPreferences()
        preferences.capacitySettings = settings
        preferences.workScope = scope
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: CalendarBusyFeed.preference)
        defaults.set([S.calendar: S.color], forKey: CalendarBusyFeed.selectionKey)
        let access = PlannerVisibleCapacity.CalendarAccess(configuration: CalendarBusyFeed.settings(in: defaults),
                                                           readable: readable, mirrorRevision: UUID())
        return try CaptureDaySummary.read(items: items, preferences: preferences, catalog: catalog,
            dependencies: dependencies, now: now, calendarEnabled: enabled, access: { access }, query: query)
    }

    @Test("排除未授权、项目范围外和已完成任务，日期不代替定时，隔天安排不提前显示")
    func visibility() throws {
        var remote = ActionFixture.item(S.remote)
        remote.planned = today
        remote.plannedClock = S.late
        remote.estimatedMinutes = S.hour
        let excluded = try PlanFacet.local(S.hidden)
        let other = PlanItem(title: S.hidden, planned: today, project: excluded, plannedClock: S.late,
                             estimatedMinutes: S.hour)
        let dateOnly = PlanItem(title: S.title, planned: today)
        let done = PlanItem(title: S.hidden, status: .done, planned: today, completed: now, plannedClock: S.late)
        let later = PlanItem(title: S.hidden, planned: tomorrow, plannedClock: S.now)
        let rows = [remote, other, done, later, dateOnly]
        let scope = PlanWorkScope(excludedProjects: [excluded.id])
        let local = try read(rows, scope: scope)
        #expect(local.next == S.empty)
        #expect(local.capacity.contains(S.unestimated))
        #expect(local.capacity.contains(S.noTask))
        let shared = try read(rows, catalog: ActionFixture.catalog([remote]), scope: scope)
        #expect(shared.next == S.late.label + S.separator + S.remote)
        #expect(shared.capacity.contains(S.noTime))
        #expect(throws: Problem.self) { try read(rows, scope: .init(includedFolders: [S.remote])) }
    }

    @Test("分段任务跨过第一段后显示下一段，日预算只计今天的预留分钟")
    func parts() throws {
        var item = PlanItem(title: S.title)
        try item.setScheduleParts([
            .init(day: today, clock: S.early, minutes: S.half),
            .init(day: today, clock: S.late, minutes: S.half),
            .init(day: tomorrow, clock: S.early, minutes: S.half)
        ])
        let result = try read([item])
        #expect(result.capacity.contains(S.noTime))
        #expect(result.next == S.late.label + S.separator + S.title)
    }

    @Test("按件计上限不读取日历，前置尚未完成的任务不作为可执行项")
    func countAndDependency() throws {
        let earlier = PlanItem(title: S.title, planned: today, plannedClock: S.now)
        let dependent = PlanItem(title: S.hidden, planned: today, plannedClock: S.late)
        let edge = PlanDependency(predecessorID: earlier.id, successorID: dependent.id)
        var settings = S.today
        settings.mode = .count
        settings.includeUnavailableInWorkload = true
        let result = try read([earlier, dependent], dependencies: [edge], settings: settings,
                              enabled: true, readable: true)
        #expect(result.next == S.empty)
        #expect(result.capacity == S.tooMany)
    }

    @Test("未授权不触发读取，已授权只扣重叠日历区间的并集")
    func calendar() throws {
        let denied = try read([], enabled: true)
        #expect(denied.capacity.contains(S.noCalendar))
        #expect(denied.capacity.contains(S.noTask))
        let start = try #require(S.early.exactDate(on: today))
        let span = CalendarBusySpan(start: start, end: now, isAllDay: false)
        let loaded = try read([], enabled: true, readable: true) { range in
            #expect(range.start == today && range.end == tomorrow)
            return .init(status: .ready, spans: [span, span])
        }
        #expect(!loaded.capacity.contains(S.noCalendar))
        #expect(loaded.capacity.contains(S.occupied))
        #expect(loaded.capacity.contains(S.deducted))
        let item = PlanItem(title: S.title, planned: today, estimatedMinutes: S.half)
        #expect(try read([item]).capacity.contains(S.halfTime))
    }

    @Test("损坏任务与重复标识不返回部分结果")
    func invalid() throws {
        let item = PlanItem(title: S.title, planned: today)
        #expect(throws: Problem.self) { try read([item, item]) }
        #expect(throws: Problem.self) { try read([.init(title: S.hidden, plannedClock: S.now)]) }
    }

    @Test("退出菜单后已取消的计算不再读取日历或返回内容")
    func cancelled() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try read([], enabled: true, readable: true)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @MainActor @Test("专注时长直接使用当前计时器，不读取任务内容或启动计时")
    func timer() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            #expect(CaptureDaySummary.focusLabel(model) == S.idle)
            let session = FocusSessionState(item: PlanItem(title: S.hidden), returnFilter: .init())
            session.elapsedSeconds = FocusTimerMath.secondsPerMinute
            model.planner.focusSession = session
            defer { model.planner.focusSession = nil }
            #expect(CaptureDaySummary.focusLabel(model) == S.focus)
            #expect(!session.running)
        }
    }
}
