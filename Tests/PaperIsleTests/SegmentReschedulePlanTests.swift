import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("单段智能改期")
struct SegmentReschedulePlanTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let wednesday = 2, friday = 4, saturday = 5
        static let hour = PlanClock.minutesPerHour, half = hour / 2, spent = 45
        static let evening = 20, next = 21, end = 22
        static let title = "课程练习"
        static let settings = PlanCapacitySettings(dailyWorkMinutes: hour * 2,
            workdayStart: .init(hour: evening, minute: .zero), workdayEnd: .init(hour: end, minute: .zero))
    }
    private typealias F = Sample
    private let monday: Date
    private let version = UUID()

    init() throws { monday = try WeekPolicy.decode(F.monday) }

    private func date(_ offset: Int) throws -> Date {
        try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: monday))
    }

    private func part(_ offset: Int = .zero, hour: Int = F.evening, minutes: Int = F.hour,
                      pinned: Bool? = nil) throws -> PlanSchedulePart {
        PlanSchedulePart(day: try date(offset), clock: .init(hour: hour, minute: .zero),
                         minutes: minutes, schedulePinned: pinned)
    }

    private func task(_ parts: [PlanSchedulePart], due: Date? = nil) throws -> PlanItem {
        var item = PlanItem(title: F.title, due: due, estimatedMinutes: parts.reduce(.zero) { $0 + $1.minutes })
        try item.setScheduleParts(parts)
        return item
    }

    private func plan(_ item: PlanItem, parts: [PlanSchedulePart]? = nil, now: Date? = nil,
                      settings: PlanCapacitySettings = F.settings, others: [PlanItem] = [],
                      dependencies: [PlanDependency] = []) throws -> SegmentReschedulePlan {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        return try SegmentReschedulePlan(original: item, parts: parts ?? item.scheduleParts ?? [], version: version,
            now: now ?? monday, items: [item] + others, catalog: nil, preferences: .init(capacitySettings: settings),
            dependencies: dependencies, archive: .init(home: home))
    }

    @Test("只移动被会议打断的中间一段，首段关联、固定时段、任务估时及精确日志保持不变")
    func moveMiddle() throws {
        let first = try part(pinned: true), second = try part(F.wednesday), last = try part(F.friday)
        var original = try task([first, second, last])
        let start = try first.interval().start
        try original.recordWork(.init(kind: .manual, spans: [
            .init(start: start, end: start.addingTimeInterval(Double(F.spent) * GanttSlotPlan.secondsPerMinute))
        ]))
        let end = try second.interval().end
        let meeting = CalendarBusySpan(start: end.addingTimeInterval(-Double(F.half) * GanttSlotPlan.secondsPerMinute),
                                       end: end, isAllDay: false)
        let plan = try plan(original, now: second.day)
        let suggestions = try plan.suggestions(for: second.id, includeWeekends: false, calendarEnabled: true) { _ in
            .init(status: .ready, spans: [meeting, meeting])
        }
        let moved = try #require(suggestions.first)
        #expect(moved.id == second.id && moved.minutes == second.minutes)
        #expect(moved.day == second.day && moved.clock.hour == F.next && moved.clock.minute == .zero)
        let tomorrow = try date(F.wednesday + 1)
        #expect(suggestions.contains { $0.day == tomorrow && $0.clock == second.clock })
        #expect(suggestions.allSatisfy { $0.day < last.day })
        let parts = [first, moved, last]
        try self.plan(original, parts: parts, now: second.day).recheck([second.id: moved], calendarEnabled: true) { _ in
            .init(status: .ready, spans: [meeting])
        }
        var result = original
        try result.setScheduleParts(parts)
        #expect(result.planned == original.planned && result.plannedClock == original.plannedClock)
        #expect(result.scheduleParts?.first == first && result.scheduleParts?.last == last)
        #expect(result.actualMinutes == F.spent && result.workLog == original.workLog)
        #expect(result.estimatedMinutes == original.estimatedMinutes && result.scheduledPartMinutes == original.scheduledPartMinutes)
        #expect(throws: Problem.self) {
            try plan.suggestions(for: first.id, includeWeekends: true, calendarEnabled: false)
        }
    }

    @Test("按分钟给其他段留容量，按件只占一个名额，移前的时段不重扣")
    func ownCapacity() throws {
        let first = try part(hour: F.evening - 1), second = try part()
        let item = try task([first, second], due: monday)
        var settings = F.settings
        settings.workdayStart = first.clock
        let sufficient = try plan(item, settings: settings)
        let options = try sufficient.suggestions(for: second.id, includeWeekends: false, calendarEnabled: false)
        #expect(!options.isEmpty)
        #expect(options.allSatisfy { $0.day == monday && $0.clock > second.clock })
        settings.dailyWorkMinutes = F.hour
        let short = try plan(item, settings: settings)
        #expect(try short.suggestions(for: second.id, includeWeekends: false, calendarEnabled: false).isEmpty)
        settings.mode = .count
        settings.dailyCountLimit = WorkloadPolicy.capacityRange.lowerBound
        let counted = try plan(item, settings: settings)
        #expect(try counted.suggestions(for: second.id, includeWeekends: false, calendarEnabled: false) == options)
        let floating = PlanItem(title: "校稿", planned: monday)
        let full = try plan(item, settings: settings, others: [floating])
        #expect(try full.suggestions(for: second.id, includeWeekends: false, calendarEnabled: false).isEmpty)
    }

    @Test("既不能越过相邻的分段，也不能跨过已安排的后续任务")
    func sequence() throws {
        let first = try part(hour: F.evening - 1), second = try part(), last = try part(hour: F.next)
        let slots = try plan(task([first, second, last]))
        #expect(try slots.suggestions(for: second.id, includeWeekends: true, calendarEnabled: false).isEmpty)
        let item = try task([second])
        let future = PlanItem(title: "总结", planned: try date(1))
        let dependency = PlanDependency(predecessorID: item.id, successorID: future.id)
        let limited = try plan(item, others: [future], dependencies: [dependency])
        let options = try limited.suggestions(for: second.id, includeWeekends: true, calendarEnabled: false)
        #expect(!options.isEmpty && options.allSatisfy { $0.day == monday })
        let blocked = PlanDependency(predecessorID: future.id, successorID: item.id)
        #expect(throws: Problem.self) { try plan(item, others: [future], dependencies: [blocked]) }
    }

    @Test("分钟级短段能紧贴上级截止，不能将时间网格的最小时长写入分段")
    func shortPart() throws {
        let minutes = 5
        let source = try part(minutes: minutes)
        let deadline = try #require(PlanClock(hour: F.next, minute: .zero).exactDate(on: monday))
        let parent = PlanItem(title: "阅读", due: deadline)
        var item = try task([source])
        item.localParentID = parent.id
        let plan = try plan(item, others: [parent])
        let event = CalendarBusySpan(start: try source.interval().start,
            end: deadline.addingTimeInterval(-Double(minutes) * GanttSlotPlan.secondsPerMinute), isAllDay: false)
        let options = try plan.suggestions(for: source.id, includeWeekends: false, calendarEnabled: true) { _ in
            .init(status: .ready, spans: [event])
        }
        #expect(options.count == 1)
        let option = try #require(options.first)
        #expect(option.minutes == minutes)
        #expect(try option.interval().end == deadline)
    }

    @Test("指定段变动后按已选时刻复检，支持候选排名变化，拒绝新增事件、未核实日历和过期时间")
    func revalidate() throws {
        let source = try part()
        let original = try task([source])
        let moved = PlanSchedulePart(id: source.id, day: source.day,
                                     clock: .init(hour: F.next, minute: .zero), minutes: source.minutes)
        let selected = [moved.id: moved]
        let justMoved = try plan(original, parts: [moved])
        let span = try moved.interval()
        let meeting = CalendarBusySpan(start: span.start, end: span.end, isAllDay: false)
        try justMoved.recheck(selected, calendarEnabled: true) { _ in .init(status: .ready) }
        #expect(throws: Problem.self) {
            try justMoved.recheck(selected, calendarEnabled: true) { _ in .init(status: .ready, spans: [meeting]) }
        }
        for status in [CalendarBusyFeed.Status.partial, .missing, .denied, .off, .interrupted] {
            #expect(throws: Problem.self) {
                try justMoved.recheck(selected, calendarEnabled: true) { _ in .init(status: status) }
            }
        }
        let stale = try plan(original, parts: [moved], now: span.end)
        #expect(throws: Problem.self) { try stale.recheck(selected, calendarEnabled: false) }
        #expect(throws: Problem.self) { try justMoved.recheck([source.id: source], calendarEnabled: false) }
    }

    @Test("未授权与异常日历不生成推荐，关闭读取后不查询日历")
    func calendarScope() throws {
        let source = try part()
        let item = try task([source])
        let plan = try plan(item)
        #expect(throws: Problem.self) {
            try plan.suggestions(for: source.id, includeWeekends: false, calendarEnabled: true) { _ in
                .init(status: .partial)
            }
        }
        #expect(throws: Problem.self) {
            try plan.suggestions(for: source.id, includeWeekends: false, calendarEnabled: true) { range in
                .init(status: .ready, spans: [.init(start: range.end, end: range.start, isAllDay: false)])
            }
        }
        let options = try plan.suggestions(for: source.id, includeWeekends: false, calendarEnabled: false) { _ in
            Issue.record("日历关闭时不应查询")
            return .init(status: .off)
        }
        #expect(!options.isEmpty)
    }

    @Test("默认排除周末，显式允许时只安排在截止日前")
    func weekend() throws {
        let source = try part(F.saturday)
        let item = try task([source], due: source.day)
        let plan = try plan(item)
        #expect(try plan.suggestions(for: source.id, includeWeekends: false, calendarEnabled: false).isEmpty)
        let options = try plan.suggestions(for: source.id, includeWeekends: true, calendarEnabled: false)
        #expect(!options.isEmpty && options.allSatisfy { $0.day == source.day })
    }

    @Test("跨时区改首段时不得重写后续固定段的原时区")
    func originalZone() throws {
        var calendar = PlanPolicy.calendar
        let different = calendar.timeZone.identifier == "Asia/Shanghai" ? "Europe/London" : "Asia/Shanghai"
        calendar.timeZone = try #require(TimeZone(identifier: different))
        let first = try part(), fixed = try part(F.friday, pinned: true)
        var item = PlanItem(title: F.title)
        try item.setScheduleParts([first, fixed], calendar: calendar)
        let stored = try #require(item.scheduleParts)
        var draft = try PlanPartsEditorDraft(item, version: version, settings: F.settings, now: monday)
        draft.rows[draft.rows.startIndex].day = try date(F.wednesday)
        draft.reason = F.title
        #expect(throws: Problem.self) { try draft.previewParts() }
        #expect(throws: Problem.self) { try draft.checkedParts() }
        #expect(throws: Problem.self) { try plan(item) }
        #expect(item.scheduleParts == stored)
    }

    @Test("网格拖动后查找替代时间从目标时刻起，保留已调整的时长和首段关联")
    func dragAnchor() throws {
        let first = try part(), source = try part(F.wednesday)
        let item = try task([first, source])
        var drag = source
        drag.day = try date(F.friday)
        drag.clock = PlanClock(hour: F.next, minute: .zero)
        drag.minutes = F.half
        let plan = try plan(item, parts: [first, drag])
        let span = try drag.interval()
        let event = CalendarBusySpan(start: span.start, end: span.end, isAllDay: false)
        let suggestions = try plan.suggestions(for: drag.id, includeWeekends: false,
                                               calendarEnabled: true, anchor: drag) { _ in
            .init(status: .ready, spans: [event])
        }
        let selected = try #require(suggestions.first)
        #expect(try selected.interval().start == span.end)
        #expect(suggestions.allSatisfy { $0.id == source.id && $0.minutes == F.half })
        #expect(throws: Problem.self) {
            try plan.suggestions(for: drag.id, includeWeekends: false, calendarEnabled: false, anchor: source)
        }
    }

    @Test("从已固定的普通排期转分段时，显式解除固定不会被二次归一覆盖")
    func releasePin() throws {
        let source = try part()
        var item = PlanItem(title: F.title, planned: source.day, plannedClock: source.clock,
                            estimatedMinutes: source.minutes, schedulePinned: true)
        var draft = try PlanPartsEditorDraft(item, version: version, settings: F.settings, now: monday)
        #expect(draft.rows.first?.schedulePinned == true)
        draft.rows[draft.rows.startIndex].schedulePinned = false
        try item.setScheduleParts(draft.checkedParts())
        #expect(item.schedulePinned == nil && item.scheduleParts?.first?.schedulePinned == nil)
    }

    @Test("非法、身份不一致和越界输入必须拒绝")
    func invalid() throws {
        let source = try part(), item = try task([source])
        let valid = try plan(item)
        #expect(throws: Problem.self) {
            try valid.suggestions(for: UUID(), includeWeekends: false, calendarEnabled: false)
        }
        #expect(throws: Problem.self) { try plan(item, others: [item]) }
        #expect(throws: Problem.self) { try plan(item, parts: [source, source]) }
        #expect(throws: Problem.self) { try plan(item, parts: []) }
        #expect(throws: Problem.self) { try plan(item, now: Date(timeIntervalSinceReferenceDate: .infinity)) }
        var completed = item
        completed.status = .done
        #expect(throws: Problem.self) { try plan(completed) }
    }
}
