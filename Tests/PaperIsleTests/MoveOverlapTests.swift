import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("批量顺延的时段冲突与复核")
struct MoveOverlapTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let hour = PlanClock.minutesPerHour, half = hour / 2
        static let evening = PlanClock(hour: 20, minute: .zero)
        static let midway = PlanClock(hour: evening.hour, minute: half)
        static let after = PlanClock(hour: evening.hour + 1, minute: .zero)
        static let beforeMidnight = PlanClock(hour: PlanClock.maxHour, minute: half)
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let remote = "exercise"
        static let secondOffset = TimeInterval(1)
        static let one = 1, two = 2, three = 3
        static let first = "阶段练习", second = "整理资料", other = "补充笔记", reason = "顺延计划"
    }
    private typealias S = Sample
    private let monday: Date, tuesday: Date, wednesday: Date

    init() throws {
        let first = try WeekPolicy.decode(S.monday)
        monday = first
        tuesday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: S.one, to: first))
        wednesday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: S.two, to: first))
    }

    private func task(_ title: String, _ day: Date, clock: PlanClock? = S.evening) -> PlanItem {
        PlanItem(title: title, planned: day, plannedClock: clock, estimatedMinutes: S.hour)
    }

    private func meeting(_ day: Date) throws -> CalendarBusySpan {
        let start = try #require(S.midway.exactDate(on: day))
        let end = try #require(S.after.exactDate(on: day))
        return CalendarBusySpan(start: start, end: end, isAllDay: false)
    }

    @Test("同批互撞与日历重叠按任务计数，实际记录和仅排日期的任务不会变为重复占用")
    func sameSlot() throws {
        var first = task(S.first, monday)
        let held = try meeting(monday)
        try first.recordWork(.init(kind: .manual, spans: [.init(start: held.start, end: held.end)]))
        let second = task(S.second, tuesday)
        let floating = task(S.other, monday, clock: nil)
        let all = [first, second, floating]
        let changes = Dictionary(uniqueKeysWithValues: all.map { ($0.id, wednesday) })
        let event = try meeting(wednesday)
        let busy = CalendarBusyFeed.Result(status: .ready, spans: [event, event])
        let check = try MoveCapacity(items: all, changes: changes, busy: busy)
        let day = try #require(check.days.first)
        #expect(check.restricted.isEmpty && !day.after.isOverloaded)
        #expect(check.conflicts == Set([first.id, second.id]))
        #expect(day.conflicts == S.two)
        #expect(day.after.meetingMinutes == S.half && day.after.scheduledMinutes == S.hour * S.three)
        #expect(check.overlaps[first.id]?.task?.duration == TimeInterval(S.hour) * GanttSlotPlan.secondsPerMinute)
        #expect(check.overlaps[first.id]?.meeting == DateInterval(start: event.start, end: event.end))
        #expect(!check.permitsConfirmation(acknowledged: false))
        #expect(check.permitsConfirmation(acknowledged: true))
        let remaining = changes.filter { !check.conflicts.contains($0.key) }
        let safe = try MoveCapacity(items: all, changes: remaining, busy: busy)
        #expect(safe.conflicts.isEmpty && safe.permitsConfirmation(acknowledged: false))
        #expect(safe.days.first?.after.scheduledMinutes == S.hour)
        #expect(first.actualSeconds == S.half * PlanWorkPolicy.secondsPerMinute)
    }

    @Test("两项互换日期按最终状态计算，移出其中一项后恢复原时段并重新识别重叠")
    func swap() throws {
        let first = task(S.first, monday), second = task(S.second, tuesday)
        let items = [first, second]
        let swap = try MoveCapacity(items: items, changes: [first.id: tuesday, second.id: monday])
        #expect(swap.conflicts.isEmpty && swap.days.allSatisfy { $0.after.scheduledMinutes == S.hour })
        let omitted = try MoveCapacity(items: items, changes: [first.id: tuesday])
        #expect(omitted.conflicts == [first.id])
        #expect(!omitted.permitsConfirmation(acknowledged: false))
    }

    @Test("跨日分段只检查实际占用，首段镜像不重复扣减，相邻时段允许衔接")
    func parts() throws {
        var other = PlanItem(title: S.other, estimatedMinutes: S.hour * S.two)
        try other.setScheduleParts([
            .init(day: tuesday, clock: S.evening, minutes: S.hour),
            .init(day: wednesday, clock: S.midway, minutes: S.half)
        ])
        let first = task(S.first, monday, clock: S.after), second = task(S.second, monday)
        let preview = try MoveCapacity(items: [other, first, second], changes: [first.id: tuesday, second.id: wednesday])
        #expect(preview.conflicts == [second.id])
        #expect(preview.days.first?.after.scheduledMinutes == S.hour * S.two)
        #expect(preview.days.last?.after.scheduledMinutes == S.hour + S.half)
        #expect(preview.overlaps[second.id]?.task?.duration == TimeInterval(S.half) * GanttSlotPlan.secondsPerMinute)
    }

    @Test("只有日期的任务不受日历未核实影响，定时任务需要明确核对")
    func incomplete() throws {
        let timed = task(S.first, monday), floating = task(S.second, monday, clock: nil)
        let check = try MoveCapacity(items: [timed, floating], changes: [timed.id: tuesday, floating.id: tuesday],
                                     busy: .init(status: .partial))
        #expect(check.unverified == [timed.id])
        #expect(!check.permitsConfirmation(acknowledged: false))
        #expect(check.permitsConfirmation(acknowledged: true))
        #expect(check.days.first?.remainingAfter == nil)
    }

    @Test("窗口外的日程也会阻止静默顺延，展示日历、全天事件和重复日程不会改变复检结果")
    func calendarChanged() throws {
        let item = task(S.first, monday)
        let settings = PlanCapacitySettings(availabilityWindows: [:])
        func review(_ spans: [CalendarBusySpan]) throws -> MoveCapacity {
            try MoveCapacity(items: [item], changes: [item.id: tuesday], settings: settings,
                             busy: .init(status: .ready, spans: spans))
        }
        let event = try meeting(tuesday)
        var visible = event
        visible.displayOnly = true
        let allDay = CalendarBusySpan(start: tuesday, end: wednesday, isAllDay: true)
        let original = try review([visible, allDay])
        let fresh = try review([event, event])
        #expect(original.conflicts.isEmpty && fresh.conflicts == [item.id])
        #expect(original.days.first?.after == fresh.days.first?.after)
        #expect(fresh != original)
        #expect(try review([event]) == fresh)
        #expect(throws: Problem.self) { try review([try meeting(wednesday)]) }
        #expect(throws: Problem.self) { try review(Array(repeating: event, count: GanttSlotPlan.maxEvents + S.one)) }
    }

    @Test("预算时段外新增第二个冲突也必须重新确认")
    func additionalMeeting() throws {
        let item = task(S.first, monday)
        let settings = PlanCapacitySettings(availabilityWindows: [:])
        let start = try #require(S.evening.exactDate(on: tuesday))
        let first = CalendarBusySpan(start: start, end: start.addingTimeInterval(S.secondOffset), isAllDay: false)
        let second = try meeting(tuesday)
        let old = try MoveCapacity(items: [item], changes: [item.id: tuesday], settings: settings,
                                   busy: .init(status: .ready, spans: [first]))
        let current = try MoveCapacity(items: [item], changes: [item.id: tuesday], settings: settings,
                                       busy: .init(status: .ready, spans: [second, first]))
        #expect(old.days == current.days && old.overlaps == current.overlaps)
        #expect(old != current)
    }

    @Test("返回 OmniFocus 原计划日会恢复秒级时刻，周预览与批量提交用同一截止限制")
    func restoredClock() throws {
        let next = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
        let cutoff = try #require(S.evening.exactDate(on: next))
        let exact = cutoff.addingTimeInterval(S.secondOffset)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [S.remote], parents: [:],
                                  tags: [], plannedDates: [S.remote: exact], displayOnly: [])
        let item = PlanItem(title: S.first, origin: .omniFocus, planned: monday, due: cutoff,
                            remoteID: S.remote, remotePlan: next)
        let changes = [item.id: next]
        let preview = try MoveCapacity(items: [item], changes: changes, catalog: catalog)
        #expect(preview.restricted == [item.id] && !preview.permitsConfirmation(acknowledged: true))
        let week = try WeekSchedule(items: [item], start: monday, catalog: catalog)
        let page = try week.preview(.init(changes: changes))
        #expect(page.conflicts == [item.id])
        #expect(page.changed.first?.targetClock(on: next) == S.evening)
        let hidden = try WeekSchedule(items: [item], start: monday, constraintCatalog: catalog)
        let masked = try hidden.preview(.init(changes: changes))
        #expect(masked.conflicts == [item.id] && masked.changed.first?.targetClock(on: next) == nil)
        let limits = try GanttDateBounds.Index(timeBlocks: [item], catalog: catalog)
        #expect(throws: Problem.self) { try limits.validateMove(item, to: next) }
        var manual = item
        manual.plannedClock = S.morning
        let local = try GanttDateBounds.Index(timeBlocks: [manual], catalog: catalog)
        try local.validateMove(manual, to: next)
    }

    @Test("夜间顺延核对跨午夜尾段，次日会议不扣目标日容量")
    func spill() throws {
        let item = task(S.first, monday, clock: S.beforeMidnight)
        let end = wednesday.addingTimeInterval(TimeInterval(S.half) * GanttSlotPlan.secondsPerMinute)
        let busy = CalendarBusySpan(start: wednesday, end: end, isAllDay: false)
        let check = try MoveCapacity(items: [item], changes: [item.id: tuesday], query: { range in
            #expect(range.start == tuesday && range.end == end)
            return .init(status: .ready, spans: [busy])
        })
        #expect(check.overlaps[item.id]?.meeting == DateInterval(start: wednesday, end: end))
        #expect(check.days.first?.after.meetingMinutes == .zero)
    }

    @Test("固定任务不能通过勾选重叠或伪造下周草稿绕过固定排期")
    func pinned() throws {
        var first = task(S.first, monday)
        first.schedulePinned = true
        let preview = try MoveCapacity(items: [first], changes: [first.id: tuesday])
        #expect(preview.restricted == [first.id] && !preview.permitsConfirmation(acknowledged: true))
        let board = try WeekSchedule(items: [first], start: monday)
        let initial = try board.preview(.init())
        #expect(initial.selectable.isEmpty && initial.waiting.first?.pinned == true)
        let next = try #require(board.days.first)
        #expect(throws: Problem.self) { try board.validate(changes: [first.id: next], reason: S.reason) }
    }
}
