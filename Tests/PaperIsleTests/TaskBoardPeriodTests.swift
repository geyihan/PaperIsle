import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("看板周期与实际投入")
struct TaskBoardPeriodTests {
    private enum Sample {
        static let week = "2026-12-28"
        static let newYear = DateComponents(year: 2027, month: 1, day: 1)
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let evening = PlanClock(hour: 23, minute: 45)
        static let quarter = 15, legacyMinutes = 32, undatedSeconds = 9
        static let early: TimeInterval = -14.75, late: TimeInterval = 22.25
        static let before = 14, after = 23, partial = 12
        static let title = "章节练习"
        static let child = "lesson"
        static let durationDays = 3
        static let longEstimate = durationDays * PlanCapacitySettings.defaultWorkMinutes
        static let transitions = [
            DateComponents(year: 2025, month: 3, day: 9),
            DateComponents(year: 2025, month: 4, day: 6),
            DateComponents(year: 2025, month: 10, day: 5),
            DateComponents(year: 2025, month: 11, day: 2)
        ]
        static let afterTransition = PlanClock(hour: 4, minute: .zero)
    }

    private let monday: Date, lastDay: Date, newYear: Date, nextMonday: Date

    init() throws {
        let calendar = PlanPolicy.calendar
        let start = try WeekPolicy.decode(Sample.week)
        let boundary = try #require(calendar.date(from: Sample.newYear))
        monday = start
        newYear = boundary
        lastDay = try #require(calendar.date(byAdding: .day, value: WeekPolicy.prior, to: boundary))
        nextMonday = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
    }

    private func card(_ item: PlanItem) -> TaskBoardScope.Card {
        .init(item: item, parent: nil, action: nil, deadline: item.due, execution: item.status)
    }

    @Test("时区偏移变化日按日历划界，午夜两侧归日加和等于真实秒数")
    func clockTransitions() throws {
        for components in Sample.transitions {
            let day = try #require(PlanPolicy.calendar.date(from: components))
            let first = TaskBoardPeriod(focus: day), second = TaskBoardPeriod(focus: first.interval.end)
            let start = first.interval.start
            let end = try #require(Sample.afterTransition.exactDate(on: second.focus))
            var item = PlanItem(title: Sample.title, status: .done, completed: end)
            try item.recordWork(.init(kind: .manual, spans: [.init(start: start, end: end)]))
            let row = card(item)
            let before = first.metrics(for: row, now: end), after = second.metrics(for: row, now: end)
            #expect(!before.inPeriod && after.inPeriod)
            #expect(before.actualSeconds == Int(first.interval.end.timeIntervalSince(start)))
            #expect(after.actualSeconds == Int(end.timeIntervalSince(second.interval.start)))
            #expect(before.actualSeconds + after.actualSeconds == item.actualSeconds)
        }
    }

    @Test("默认日视图，周一跨年，月末不含下月补齐格，切换单位不重置选中日")
    func navigation() throws {
        var cursor = TaskBoardPeriod(focus: lastDay)
        try cursor.validate()
        #expect(cursor.unit == .day && cursor.subset == .period)
        #expect(cursor.interval.start == lastDay && cursor.interval.end == newYear)
        #expect(cursor.contains(lastDay) && !cursor.contains(newYear))
        #expect(cursor.shifting(WeekPolicy.next) == newYear)
        cursor.unit = .week
        #expect(cursor.interval == DateInterval(start: monday, end: nextMonday))
        #expect(cursor.contains(newYear) && !cursor.contains(nextMonday))
        cursor.unit = .month
        #expect(cursor.focus == lastDay && cursor.interval.end == newYear)
        #expect(!cursor.contains(newYear))
        cursor.focus = try #require(cursor.shifting(WeekPolicy.next))
        #expect(cursor.interval.start == newYear && !cursor.contains(lastDay))
        #expect(cursor.shifting(WeekPolicy.prior) == lastDay)
    }

    @Test("拒绝非法日期和越界步数，导航不能跨过计划中心时间边界")
    func invalidCursor() {
        let cursor = TaskBoardPeriod(focus: Date(timeIntervalSinceReferenceDate: .nan))
        #expect(throws: Problem.self) { try cursor.validate() }
        #expect(cursor.shifting(WeekPolicy.next) == nil)
        let lower = TaskBoardPeriod(focus: PlanPolicy.earliest)
        let upper = TaskBoardPeriod(focus: PlanPolicy.latest)
        #expect(lower.shifting(WeekPolicy.prior) == nil && upper.shifting(WeekPolicy.next) == nil)
        #expect(lower.shifting(.max) == nil && upper.shifting(.min) == nil)
    }

    @Test("同日多段、首段镜像和截止合为一卡，午夜结束不占次日，末段以前不转入此前未完成")
    func segments() throws {
        var task = PlanItem(title: Sample.title, due: newYear)
        let first = PlanSchedulePart(day: monday, clock: Sample.morning, minutes: Sample.quarter)
        let second = PlanSchedulePart(day: monday, clock: Sample.evening, minutes: Sample.quarter)
        let third = PlanSchedulePart(day: newYear, clock: Sample.morning, minutes: Sample.quarter)
        try task.setScheduleParts([third, first, second])
        let row = card(task)
        let start = TaskBoardPeriod(focus: monday).metrics(for: row, now: nextMonday)
        #expect(start.firstPartIndex == .zero && start.partCount == 2 && start.totalParts == 3)
        let gap = TaskBoardPeriod(focus: try second.interval().end).metrics(for: row, now: nextMonday)
        #expect(!gap.inPeriod && !gap.overdue && !gap.unscheduled && gap.firstPartIndex == nil)
        let end = TaskBoardPeriod(focus: newYear).metrics(for: row, now: nextMonday)
        #expect(end.firstPartIndex == 2 && end.partCount == 1 && !end.overdue)
        let after = TaskBoardPeriod(focus: nextMonday).metrics(for: row, now: nextMonday)
        #expect(!after.inPeriod && after.matches(.overdue, lane: .queue))
        let future = TaskBoardPeriod(focus: nextMonday).metrics(for: row, now: lastDay)
        #expect(!future.overdue)
        let month = TaskBoardPeriod(unit: .month, focus: newYear).metrics(for: row, now: nextMonday)
        #expect(month.partCount == 1 && month.firstPartIndex == 2)
        let week = TaskBoardPeriod(unit: .week, focus: newYear).metrics(for: row, now: nextMonday)
        #expect(week.partCount == 3 && week.matches(.doing, lane: .doing))
        #expect(!week.matches(.doing, lane: .waiting))
        var summary = TaskBoardPeriod.Summary()
        for _ in [first, second, third] { summary.include(row, metrics: week, lane: .doing) }
        #expect(summary.total == 1 && summary.doing == 1 && summary.actualSeconds == .zero)
    }

    @Test("明确工期覆盖跨月的每一天，首日时刻不重复，结束日后才归此前未完成")
    func declaredDuration() throws {
        var item = PlanItem(title: Sample.title, planned: lastDay, plannedClock: Sample.morning,
                            durationDays: Sample.durationDays)
        let started = try #require(Sample.morning.exactDate(on: lastDay))
        try item.recordWork(.init(kind: .manual, spans: [
            .init(start: started, end: started.addingTimeInterval(TimeInterval(Sample.partial)))
        ]))
        let scope = try TaskBoardScope(items: [item], catalog: nil, version: UUID(), enabled: false, now: nextMonday)
        let row = try #require(scope.cards[item.id])
        let first = TaskBoardPeriod(focus: lastDay)
        let middle = TaskBoardPeriod(focus: newYear)
        let end = TaskBoardPeriod(focus: middle.interval.end)
        #expect(row.explicitEnd == end.focus)
        #expect(!TaskBoardPeriod(focus: monday).metrics(for: row, now: nextMonday).inPeriod)
        for period in [first, middle, end] {
            let metrics = period.metrics(for: row, now: nextMonday)
            #expect(metrics.inPeriod && !metrics.overdue && !metrics.unscheduled)
            let label = try #require(TaskBoardCardDetail(row, metrics: metrics, period: period).schedule)
            #expect(label.contains(lastDay.formatted(Desktop.dateFormat.year())))
            #expect(label.contains(end.focus.formatted(Desktop.dateFormat.year())))
            #expect(label.contains(Sample.morning.label) == (period == first))
        }
        let following = TaskBoardPeriod(focus: end.interval.end).metrics(for: row, now: nextMonday)
        #expect(!following.inPeriod && following.overdue)
        for period in [TaskBoardPeriod(unit: .month, focus: lastDay), TaskBoardPeriod(unit: .month, focus: newYear),
                       TaskBoardPeriod(unit: .week, focus: newYear)] {
            let board = try TaskBoardProjection(scope: scope, state: .init(), period: period)
            #expect(board.displayed == [item.id] && board.summary.total == 1)
            #expect(board.summary.actualSeconds == (period.contains(started) ? Sample.partial : .zero))
        }
    }

    @Test("长估时、里程碑和分段空档均不会产生连续工期")
    func durationExceptions() throws {
        let estimate = PlanItem(title: Sample.title, planned: lastDay, estimatedMinutes: Sample.longEstimate)
        let milestone = PlanItem(title: Sample.title, planned: lastDay, tags: [ActionFixture.wait],
                                 durationDays: Sample.durationDays)
        var split = PlanItem(title: Sample.title)
        try split.setScheduleParts([lastDay, nextMonday].map {
            PlanSchedulePart(day: $0, clock: Sample.morning, minutes: Sample.quarter)
        })
        var preferences = PlanPreferences()
        preferences.capacitySettings = PlanCapacitySettings(milestoneTagID: ActionFixture.wait.id)
        let scope = try TaskBoardScope(items: [estimate, milestone, split], catalog: nil, version: UUID(),
                                       enabled: false, preferences: preferences, now: nextMonday)
        let day = TaskBoardPeriod(focus: newYear)
        let board = try TaskBoardProjection(scope: scope, state: .init(), period: day)
        #expect(board.displayed.isEmpty && board.summary.actualSeconds == .zero)
        let prior = TaskBoardPeriod(focus: newYear, subset: .overdue)
        let backlog = try TaskBoardProjection(scope: scope, state: .init(), period: prior)
        #expect(backlog.displayed == [estimate.id, milestone.id])
    }

    @Test("父项日志与卡片共用截止时刻及执行身份，未来和无效日期不计时")
    func parentEffort() throws {
        var item = PlanItem(title: Sample.title)
        let end = newYear.addingTimeInterval(TimeInterval(Sample.after))
        try item.recordWork(.init(kind: .manual, spans: [.init(start: newYear, end: end)]))
        let period = TaskBoardPeriod(focus: newYear)
        let now = newYear.addingTimeInterval(TimeInterval(Sample.partial))
        let seconds = period.actualSeconds(for: item, now: now)
        #expect(seconds == Sample.partial)
        #expect(period.actualSeconds(for: item, now: lastDay) == .zero)
        #expect(period.actualSeconds(for: item, now: .distantFuture) == .zero)
        #expect(TaskBoardPeriod(focus: .distantPast).actualSeconds(for: item, now: end) == .zero)
        var summary = TaskBoardPeriod.Summary()
        summary.includeParent(item, seconds: seconds)
        summary.includeParent(item, seconds: seconds)
        #expect(summary.total == .zero && summary.done == .zero && summary.actualSeconds == seconds)
        let row = card(item)
        var overlap = TaskBoardPeriod.Summary()
        overlap.include(row, metrics: period.metrics(for: row, now: now), lane: .doing)
        overlap.includeParent(item, seconds: seconds)
        #expect(overlap.total == 1 && overlap.doing == 1 && overlap.actualSeconds == seconds)
    }

    @Test("跨月完成只归实际完成日，前日投入独立保留，分秒进位、重放与旧累计不重复")
    func effortAndCompletion() throws {
        let start = newYear.addingTimeInterval(Sample.early), finish = newYear.addingTimeInterval(Sample.late)
        var task = PlanItem(title: Sample.title, status: .done, planned: lastDay, completed: finish,
                            due: lastDay, actualMinutes: Sample.legacyMinutes)
        let session = PlanWorkSession(kind: .focus, spans: [.init(start: start, end: finish)],
                                      undatedSeconds: Sample.undatedSeconds)
        try task.recordWork(session)
        try task.recordWork(session)
        let row = card(task)
        let before = TaskBoardPeriod(focus: lastDay).metrics(for: row, now: nextMonday)
        let after = TaskBoardPeriod(focus: newYear).metrics(for: row, now: nextMonday)
        #expect(!before.inPeriod && before.actualSeconds == Sample.before)
        #expect(after.matches(.done, lane: nil) && !after.overdue && after.actualSeconds == Sample.after)
        var summary = TaskBoardPeriod.Summary()
        summary.include(row, metrics: before, lane: nil)
        summary.include(row, metrics: before, lane: nil)
        #expect(summary.total == .zero && summary.done == .zero && summary.actualSeconds == Sample.before)
        let week = TaskBoardPeriod(unit: .week, focus: monday).metrics(for: row, now: nextMonday)
        #expect(week.actualSeconds == session.seconds - Sample.undatedSeconds)
        #expect(week.actualSeconds == before.actualSeconds + after.actualSeconds)
        let current = newYear.addingTimeInterval(TimeInterval(Sample.partial))
        let partial = TaskBoardPeriod(focus: newYear).metrics(for: row, now: current)
        #expect(!partial.inPeriod && partial.actualSeconds == Sample.partial)
    }

    @Test("未排期可按截止或实际投入入选，无日期累计与未知完成日不推断")
    func independentReasons() throws {
        let period = TaskBoardPeriod(focus: newYear)
        var task = PlanItem(title: Sample.title, actualMinutes: Sample.legacyMinutes)
        let legacy = period.metrics(for: card(task), now: nextMonday)
        #expect(!legacy.inPeriod && legacy.matches(.unscheduled, lane: .doing) && legacy.actualSeconds == .zero)
        task.due = newYear
        #expect(period.metrics(for: card(task), now: nextMonday).inPeriod)
        task.due = nil
        let end = newYear.addingTimeInterval(TimeInterval(Sample.partial))
        try task.recordWork(.init(kind: .manual, spans: [.init(start: newYear, end: end)]))
        let logged = period.metrics(for: card(task), now: nextMonday)
        #expect(logged.inPeriod && logged.unscheduled && logged.actualSeconds == Sample.partial)
        var remote = ActionFixture.item(Sample.child)
        remote.status = .done
        remote.planned = newYear
        let unknown = period.metrics(for: card(remote), now: nextMonday)
        #expect(!unknown.inPeriod && !unknown.unscheduled && !unknown.overdue)
    }

    @Test("有投入的逾期未排期任务可从不同入口找到，切换入口不扩大汇总或在制名额")
    func overlappingFilters() throws {
        var logged = PlanItem(title: Sample.title, due: lastDay)
        let end = newYear.addingTimeInterval(TimeInterval(Sample.partial))
        try logged.recordWork(.init(kind: .manual, spans: [.init(start: newYear, end: end)]))
        let pending = PlanItem(title: Sample.title, planned: lastDay)
        let rows = [logged, pending]
        let scope = try TaskBoardScope(items: rows, catalog: nil, version: UUID(), enabled: false, now: nextMonday)
        for subset in TaskBoardPeriod.Subset.allCases {
            let period = TaskBoardPeriod(focus: newYear, subset: subset)
            let board = try TaskBoardProjection(scope: scope, state: .init(), period: period)
            let expected: Set<UUID> = switch subset {
            case .period, .doing, .unscheduled: [logged.id]
            case .done: []
            case .overdue: [logged.id, pending.id]
            }
            #expect(board.displayed == expected)
            #expect(board.summary.total == 1 && board.summary.doing == 1 && board.summary.done == .zero)
            #expect(board.summary.overdue == rows.count && board.summary.unscheduled == 1)
            #expect(board.summary.actualSeconds == Sample.partial)
            #expect(board.lanes.flatMap(\.all).count == rows.count)
        }
    }
}
