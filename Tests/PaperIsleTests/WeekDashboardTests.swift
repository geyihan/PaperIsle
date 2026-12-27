import Foundation
import Testing
@testable import PaperIsle

@Suite("周概览筛选与净容量")
struct WeekDashboardTests {
    private enum Sample {
        static let monday = DateComponents(year: 2026, month: 12, day: 28)
        static let daily = PlanCapacitySettings.defaultWorkMinutes
        static let meeting = daily - PlanClock.minutesPerHour
        static let study = PlanClock.minutesPerHour * 2
        static let countLimit = WorkloadPolicy.defaultCapacity
        static let reason = "调整学习时间"

        static func week() throws -> [Date] {
            let start = try #require(PlanPolicy.calendar.date(from: monday))
            let days = PlanFilter(scope: .week, focus: start).dates
            try #require(days.count == PlanPolicy.weekDays)
            return days
        }

        static func busy(_ start: Date, minutes: Int) throws -> CalendarBusySpan {
            let end = try #require(PlanPolicy.calendar.date(byAdding: .minute, value: minutes, to: start))
            return CalendarBusySpan(start: start, end: end, isAllDay: false)
        }
    }

    @Test("周重点和复盘遵循客户来源和工作范围，周概览临时筛选不影响重点")
    func scopedFocus() throws {
        let days = try Sample.week()
        let start = try #require(days.first)
        let folder = OmniCatalog.Folder(id: "exampleFolder", name: "示例", parentID: nil)
        let project = OmniCatalog.Project(id: "exampleProject", name: "课程", folderID: folder.id)
        let facet = PlanFacet(id: project.id, path: [folder.name, project.name])
        let remote = "exampleTask"
        let shared = PlanItem(title: "示例课程", origin: .omniFocus, planned: start, project: facet,
                              remoteID: remote, remotePlan: start)
        let privateStudy = PlanItem(title: "个人笔记", planned: start, project: facet)
        let other = PlanItem(title: "其他安排", planned: start)
        let rows = [privateStudy, shared, other]
        let catalog = OmniCatalog(folders: [folder], projects: [project], taskIDs: [remote], parents: [:],
                                  tags: [], plannedDates: [remote: start], displayOnly: [],
                                  completionStates: [remote: .init(repeating: false, past: false, modified: nil)])
        let preferences = PlanPreferences(weeklyFocus: [WeekPolicy.key(start): rows.map(\.id)])
        let filter = PlanFilter(scope: .week, focus: start, customer: .init(folderID: folder.id))
        func snapshot(_ scope: PlanFilter, _ preferences: PlanPreferences, _ tasks: [PlanItem]) throws -> PlanCalendarSnapshot {
            let request = PlanRequest(version: UUID(), restricted: preferences.workScope.active, filter: scope,
                                      omniEnabled: true, projectDisplay: .automatic, calendarEnabled: false,
                                      calendarRevision: UUID(), zone: .current, today: start, timeline: false,
                                      backlog: .unscheduled, weekBreakdown: .finished)
            return try PlanCalendarSnapshot(request: request, items: tasks, preferences: preferences,
                                            libraries: [:], catalog: catalog, dependencies: [], calendar: .init(status: .off))
        }
        let customer = try snapshot(filter, preferences, rows)
        #expect(customer.visibleRows.isEmpty && customer.focus == [shared])
        let review = try WeekReflection(items: rows, preferences: preferences, filter: filter, catalog: catalog, now: start)
        #expect(review.scope.hasPrefix(CustomerSources.omni.label))
        var restricted = preferences
        restricted.workRules = .init(excludedProjects: [project.id])
        let all = PlanFilter(scope: .week, focus: start)
        let work = try snapshot(all, restricted, rows)
        #expect(work.focus == [other])
        #expect(throws: (any Error).self) { try snapshot(all, preferences, rows + [other]) }
    }

    @Test("计划进度与临时完成分开，按原定日判断按时，多次延期只筛出一条任务")
    func completionFilters() throws {
        let days = try Sample.week()
        let today = try #require(days.last)
        let moves = zip(days, days.dropFirst()).map {
            PlanMove(from: $0, to: $1, reason: Sample.reason, at: $0)
        }
        let punctual = PlanItem(title: "读书", status: .done, planned: today, completed: today)
        let late = PlanItem(title: "实验", status: .done, planned: today, original: days.first,
                            completed: today, moves: moves)
        let extra = PlanItem(title: "补充笔记", status: .done, planned: today, completed: today, extra: true)
        let items = [
            punctual, late, extra,
            PlanItem(title: "已取消", status: .cancelled, planned: days.first, moves: moves),
            PlanItem(title: "失效", status: .done, planned: today, completed: today, missing: true, moves: moves)
        ]
        func matches(_ key: WeekPlanBreakdown) -> [PlanItem] {
            items.filter { key.matches($0, today: today) }
        }
        #expect(matches(.finished) == [punctual, late])
        #expect(matches(.onTime) == [punctual])
        #expect(matches(.extra) == [extra])
        #expect(PlanStats(items).delayed == moves.count)
        #expect(matches(.delayed) == [late])
        #expect(matches(.overdue).isEmpty && matches(.load).isEmpty)
    }

    @Test("超期按当前计划日判断，临时未完纳入负荷但不混入计划内状态")
    func openFilters() throws {
        let days = try Sample.week()
        let today = try #require(days.last)
        let active = PlanItem(title: "课程", status: .doing, planned: days.first, due: today)
        let waiting = PlanItem(title: "复习", planned: today, original: days.first, due: days.first)
        let extra = PlanItem(title: "临时练习", planned: days.first, extra: true)
        let items = [
            active, waiting, extra,
            PlanItem(title: "已取消", status: .cancelled, planned: days.first),
            PlanItem(title: "失效", status: .doing, planned: days.first, missing: true)
        ]
        func matches(_ key: WeekPlanBreakdown) -> [PlanItem] {
            items.filter { key.matches($0, today: today) }
        }
        #expect(matches(.running) == [active])
        #expect(matches(.waiting) == [waiting])
        #expect(matches(.overdue) == [active, extra])
        let morning = try #require(PlanPolicy.calendar.date(byAdding: .minute, value: Sample.daily, to: today))
        let overdue = WeekDashboardOverdue(rows: items, today: morning)
        #expect(overdue.count == matches(.overdue).count && overdue.longest == days.count - 1)
        #expect(matches(.load) == [active, waiting, extra])
        #expect(!WeekPlanBreakdown.load.matches(PlanItem(title: "待排期"), today: today))
    }

    @Test("周负荷用每日净容量之和，重叠日历只扣一次，周内单日超载仍标记")
    func hourlyLoad() throws {
        let days = try Sample.week()
        let start = try #require(days.first)
        let busy = try Sample.busy(start, minutes: Sample.meeting)
        let items = [PlanItem(title: "阅读", planned: start, estimatedMinutes: Sample.study),
                     PlanItem(title: "练习", planned: days.last)]
        let capacities = DayCapacityEngine.summarize(days: days, items: items, catalog: nil, busy: [busy, busy])
        let load = WeekDashboardLoad(start: start, capacities: capacities)
        let limit = Sample.daily * PlanPolicy.weekDays - Sample.meeting
        #expect(load.days.map(\.date) == days)
        #expect(load.used == Sample.study && load.limit == limit)
        #expect(load.unestimated == 1 && load.overloadedDays == 1)
        #expect(load.fraction == Double(Sample.study) / Double(limit))
    }

    @Test("全部未估时或净容量为零不显示百分比，按件模式保留超出上限的真实比例")
    func unknownAndCountLoad() throws {
        let days = try Sample.week()
        let start = try #require(days.first)
        let perDay = Sample.countLimit + 1
        let items = days.flatMap { day in
            (0..<perDay).map { PlanItem(title: "单词 \($0)", planned: day) }
        }
        let hourly = DayCapacityEngine.summarize(days: days, items: items, catalog: nil)
        #expect(WeekDashboardLoad(start: start, capacities: hourly).fraction == nil)
        let blocked = try days.map { try Sample.busy($0, minutes: Sample.daily) }
        let task = PlanItem(title: "写作", planned: start, estimatedMinutes: Sample.study)
        let full = DayCapacityEngine.summarize(days: days, items: [task], catalog: nil, busy: blocked)
        let noRoom = WeekDashboardLoad(start: start, capacities: full)
        #expect(noRoom.limit == .zero && noRoom.fraction == nil && noRoom.overloadedDays == 1)
        let byCount = DayCapacityEngine.summarize(days: days, items: items, catalog: nil,
                                                   settings: .init(mode: .count), busy: blocked)
        let load = WeekDashboardLoad(start: start, capacities: byCount)
        #expect(load.used == items.count && load.limit == Sample.countLimit * days.count)
        #expect(load.unestimated == items.count && load.overloadedDays == days.count)
        #expect(load.fraction == Double(perDay) / Double(Sample.countLimit))
    }

    @Test("缺日、混用计量单位、日容量字段异常时不拼凑整周比例")
    func invalidCapacity() throws {
        let days = try Sample.week()
        let start = try #require(days.first)
        let hours = DayCapacityEngine.summarize(days: days, items: [], catalog: nil)
        let counts = DayCapacityEngine.summarize(days: days, items: [], catalog: nil, settings: .init(mode: .count))
        var input = hours
        func rejected() -> Bool {
            let load = WeekDashboardLoad(start: start, capacities: input)
            return load.days.isEmpty && load.fraction == nil
        }
        input.removeValue(forKey: start)
        #expect(rejected())
        let differentUnit = try #require(counts[start])
        input[start] = differentUnit
        #expect(rejected())
        input[start] = DayCapacitySummary(date: start, mode: .hours, dailyWorkMinutes: Sample.daily,
                                          meetingMinutes: .zero, availableMinutes: Sample.daily,
                                          scheduledMinutes: .max, unestimatedCount: .zero,
                                          scheduledCount: 1, dailyCountLimit: Sample.countLimit)
        #expect(rejected())
    }
}
