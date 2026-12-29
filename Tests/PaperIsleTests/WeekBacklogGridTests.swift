import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("周待排栏与时间网格")
struct WeekBacklogGridTests {
    private let grid = UUID(), rail = UUID(), version = UUID()
    private let day: Date
    private let start = PlanClock(hour: 18, minute: 15)

    init() throws { day = try WeekPolicy.decode("2026-12-28") }

    private func receipt(_ item: PlanItem, session: UUID? = nil, fromBacklog: Bool = true,
                         generation: UUID? = nil, minute: Int? = nil) -> WeekGridDrop.Receipt {
        let payload = PlanDragPayload(sessionID: session ?? rail, storeGeneration: generation ?? version,
                                      taskID: item.id, fromBacklog: fromBacklog)
        return .init(gridSession: grid, payload: payload, day: day, minute: minute ?? start.totalMinutes, zone: .current)
    }

    private func resolve(_ drop: WeekGridDrop.Receipt, items: [PlanItem], backlog: [PlanItem] = [],
                         visible: Set<UUID> = [], dates: [Date]? = nil,
                         catalog: OmniCatalog? = nil) throws -> DayTimelineTimeProposal? {
        try WeekGridDrop.resolve(drop, gridSession: grid, backlogSession: rail, backlogItems: backlog,
                                 visibleTasks: visible, visibleDates: dates ?? [day], items: items,
                                 version: version, access: .init(catalog: catalog, items: items),
                                 catalog: catalog, settings: .init())
    }

    @Test("未排期、临近截止与上周遗留均可投到晚间，预览不编辑时长、原计划和截止日期")
    func buckets() throws {
        let prior = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -1, to: day))
        let practice = PlanItem(title: "练习", due: day)
        let reading = PlanItem(title: "阅读", planned: prior, plannedClock: start, estimatedMinutes: 45)
        let items = [practice, reading]
        for filter in WeekBacklogModel.Filter.allCases {
            let matches = try WeekBacklogModel.items(in: items, weekStart: day, today: day, filter: filter,
                catalog: nil, preferences: .init(), planFilter: .init(scope: .week, focus: day))
            if filter == .partial {
                #expect(matches.isEmpty)
                continue
            }
            let item = try #require(matches.first)
            #expect(item == (filter == .overdue ? reading : practice))
            let change = try #require(try resolve(receipt(item), items: items, backlog: matches))
            #expect(change.item == item && change.version == version)
            #expect(change.targetDay == day && change.targetClock == start)
            #expect(change.targetEstimatedMinutes == nil)
            let slot = try WeekGridDrop(item: item, day: day, minute: start.totalMinutes, catalog: nil, settings: .init())
            #expect(slot.minutes == (item.estimatedMinutes ?? PlanCapacitySettings.defaultBlock))
            #expect(!slot.exceedsDue)
        }
    }

    @Test("当前网格允许同日补时与调时，同一落点不重复提交，隐藏行和已折叠列拒绝")
    func inGrid() throws {
        var row = PlanItem(title: "复习", planned: day)
        let visible: Set<UUID> = [row.id]
        let untimed = receipt(row, session: grid)
        let assignment = try resolve(untimed, items: [row], visible: visible)
        #expect(assignment?.targetClock == start)
        #expect(throws: Problem.self) { try resolve(untimed, items: [row]) }
        #expect(throws: Problem.self) { try resolve(untimed, items: [row], visible: visible, dates: []) }
        row.plannedClock = start
        let same = receipt(row, session: grid, fromBacklog: false)
        #expect(try resolve(same, items: [row], visible: visible) == nil)
        let next = receipt(row, session: grid, fromBacklog: false, minute: start.totalMinutes + DayTimelineLayout.snapMinutes)
        #expect(try resolve(next, items: [row], visible: visible)?.item == row)
    }

    @Test("先后两次拖放只接受最后一次释放的回执，重复解码与已关闭会话不得重放")
    func lateProvider() {
        let first = receipt(PlanItem(title: "阅读"))
        let second = receipt(PlanItem(title: "练习"))
        var delivery = WeekGridDrop.Delivery.idle
        let previous = delivery.begin()
        let latest = delivery.begin()
        delivery.finish(first, token: previous)
        #expect(delivery == .waiting(latest))
        delivery.finish(second, token: latest)
        delivery.finish(first, token: previous)
        delivery.finish(first, token: latest)
        #expect(delivery == .received(second))
        let cancelled = delivery.begin()
        delivery = .idle
        delivery.finish(first, token: cancelled)
        #expect(delivery == .idle)
    }

    @Test("重复日期列和仍在旧可见列表中的隐藏日期任务拒绝排期")
    func inconsistentDates() throws {
        let row = PlanItem(title: "阅读", planned: day)
        let current = receipt(row, session: grid)
        #expect(throws: Problem.self) {
            try resolve(current, items: [row], visible: [row.id], dates: [day, day])
        }
        let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: day))
        var moved = row
        moved.planned = next
        #expect(throws: Problem.self) {
            try resolve(current, items: [moved], visible: [row.id], dates: [day])
        }
        #expect(try resolve(current, items: [moved], visible: [row.id], dates: [day, next])?.item == moved)
    }

    @Test("拒绝跨会话、旧版本、筛选失效、重复 ID、已完成、非叶任务及上级截止冲突")
    func rejected() throws {
        let early = PlanClock(hour: 15, minute: .zero)
        let parent = PlanItem(title: "学习计划", due: early.exactDate(on: day))
        let child = PlanItem(title: "学习笔记", localParentID: parent.id)
        let done = PlanItem(title: "已完成", status: .done, completed: day)
        let item = PlanItem(title: "待排")
        let all = [parent, child, done, item]
        for drop in [receipt(parent), receipt(child), receipt(done), receipt(item, generation: UUID()),
                     receipt(item, session: UUID()), receipt(item, fromBacklog: false), receipt(item, minute: -1),
                     receipt(item, minute: PlanClock.minutesPerDay), receipt(item, minute: start.totalMinutes + 1)] {
            #expect(throws: Problem.self) { try resolve(drop, items: all, backlog: all) }
        }
        #expect(throws: Problem.self) { try resolve(receipt(item), items: all, backlog: [child]) }
        #expect(throws: Problem.self) { try resolve(receipt(item), items: all + [item], backlog: [item]) }
    }

    @Test("OmniFocus 复用同步估时，关闭来源、精确午夜截止或推迟生效时拒绝排期")
    func remote() throws {
        let id = "practice"
        var action = ActionFixture.item(id)
        var catalog = ActionFixture.catalog([action])
        catalog.taskMeta?[id] = .init(estimatedMinutes: 45)
        let slot = try WeekGridDrop(item: action, day: day, minute: start.totalMinutes, catalog: catalog, settings: .init())
        #expect(slot.minutes == 45)
        let drop = receipt(action)
        let change = try #require(try resolve(drop, items: [action], backlog: [action], catalog: catalog))
        #expect(change.item.origin == .omniFocus && change.targetEstimatedMinutes == nil)
        #expect(throws: Problem.self) { try resolve(drop, items: [action], backlog: [action]) }
        catalog.taskMeta?[id] = .init(deferDate: slot.interval.end)
        #expect(throws: Problem.self) { try resolve(drop, items: [action], backlog: [action], catalog: catalog) }
        catalog.taskMeta?[id] = .init()
        action.due = day
        #expect(throws: Problem.self) { try resolve(drop, items: [action], backlog: [action], catalog: catalog) }
    }

    @Test("预览区分任务与日历占用，忽略自身、仅显示和首尾相接，不截断跨午夜估时")
    func previews() throws {
        let item = PlanItem(title: "复盘", planned: day, plannedClock: start, estimatedMinutes: 60)
        let slot = try WeekGridDrop(item: item, day: day, minute: start.totalMinutes, catalog: nil, settings: .init())
        let other = PlanItem(title: "整理", planned: day, plannedClock: start)
        let meeting = CalendarBusySpan(start: slot.interval.start, end: slot.interval.end, isAllDay: false)
        var reference = meeting
        reference.displayOnly = true
        let adjacent = CalendarBusySpan(start: day, end: slot.interval.start, isAllDay: false)
        func warning(_ rows: [PlanItem], _ spans: [CalendarBusySpan], visible: Bool = true) -> WeekGridDrop.Warning? {
            let layout = DayTimelineLayout.build(date: day, items: rows, catalog: nil, busy: spans)
            return slot.warning(for: item, snapshot: layout, calendarVisible: visible)
        }
        #expect(warning([item], [reference, adjacent]) == nil)
        #expect(warning([item, other], [reference]) == .task)
        #expect(warning([item], [meeting]) == .busy)
        #expect(warning([item], [meeting], visible: false) == nil)
        let last = PlanClock.minutesPerDay - DayTimelineLayout.snapMinutes
        let late = try WeekGridDrop(item: item, day: day, minute: last, catalog: nil, settings: .init())
        #expect(late.minutes == item.estimatedMinutes)
        #expect(late.warning(for: item, snapshot: nil, calendarVisible: false) == .overnight)
    }

    @Test("落点按坐标吸附，拒绝异常数字、越界、夏令时跳变和折返")
    func coordinates() throws {
        let height = CGFloat(PlanClock.minutesPerHour)
        #expect(WeekGridDrop.minute(y: CGFloat(start.totalMinutes) + 1, hourHeight: height) == start.totalMinutes)
        for point in [CGFloat.nan, .infinity, -1, CGFloat(PlanClock.minutesPerDay)] {
            #expect(WeekGridDrop.minute(y: point, hourHeight: height) == nil)
        }
        #expect(WeekGridDrop.minute(y: .zero, hourHeight: .zero) == nil)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        for (month, date, hour) in [(3, 8, 2), (11, 1, 1)] {
            let target = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: date)))
            let minute = PlanClock(hour: hour, minute: 30).totalMinutes
            #expect(throws: Problem.self) {
                try WeekGridDrop(item: .init(title: "测试"), day: target, minute: minute, catalog: nil,
                                 settings: .init(), calendar: calendar)
            }
        }
    }
}
