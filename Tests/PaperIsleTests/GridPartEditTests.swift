import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("时间网格单段改期与冲突确认")
struct GridPartEditTests {
    private enum Sample {
        static let monday = "2025-02-10"
        static let title = "阅读练习", other = "复习", privateTitle = "示例会议"
        static let evening = PlanClock(hour: 19, minute: .zero)
        static let newStart = PlanClock(hour: 20, minute: .zero)
        static let hour = PlanClock.minutesPerHour, step = DayTimelineLayout.snapMinutes
        static let estimate = 4 * hour
        static let reason = "分配时段"
        static let next = 1
    }
    private typealias S = Sample
    private let first: PlanSchedulePart, middle: PlanSchedulePart, last: PlanSchedulePart
    private let item: PlanItem
    private let grid = UUID(), rail = UUID(), version = UUID()

    init() throws {
        let calendar = PlanPolicy.calendar
        let monday = try WeekPolicy.decode(S.monday)
        let tuesday = try #require(calendar.date(byAdding: .day, value: S.next, to: monday))
        let wednesday = try #require(calendar.date(byAdding: .day, value: S.next, to: tuesday))
        first = .init(day: monday, clock: S.evening, minutes: S.hour)
        middle = .init(day: tuesday, clock: S.evening, minutes: S.hour)
        last = .init(day: wednesday, clock: S.evening, minutes: S.hour)
        var task = PlanItem(title: S.title, estimatedMinutes: S.estimate)
        try task.setScheduleParts([first, middle, last])
        item = task
    }

    private func resolve(id: UUID?, target: Date, time: PlanClock = S.newStart,
                         fromRail: Bool = false, visible: Bool = true, stale: Bool = false) throws -> DayTimelineTimeProposal? {
        let payload = PlanDragPayload(sessionID: fromRail ? rail : grid, storeGeneration: stale ? UUID() : version,
                                      taskID: item.id, fromBacklog: fromRail, partID: id)
        let drop = WeekGridDrop.Receipt(gridSession: grid, payload: payload, day: target,
                                        minute: time.totalMinutes, zone: .current)
        let source = DayTimelineBlock.GridID(taskID: item.id, partID: middle.id)
        return try WeekGridDrop.resolve(drop, gridSession: grid, backlogSession: rail, backlogItems: [item],
            visibleTasks: [item.id], visibleDates: [first.day, middle.day, last.day], items: [item], version: version,
            access: .init(catalog: nil, items: [item]), catalog: nil, settings: .init(),
            visibleBlocks: visible ? [source] : [])
    }

    @Test("周网格仅接受本次可见的分段，拒绝整项、过期和跨来源回执")
    func dragSource() throws {
        let proposal = try #require(try resolve(id: middle.id, target: first.day))
        let edit = try GridPartEdit(proposal)
        var changed = middle
        changed.day = first.day
        changed.clock = S.newStart
        #expect(edit.parts == [first, changed, last])
        #expect(proposal.targetEstimatedMinutes == nil && proposal.partMinutes == nil)
        #expect(try resolve(id: middle.id, target: middle.day, time: S.evening) == nil)
        #expect(throws: Problem.self) { try resolve(id: middle.id, target: middle.day, stale: true) }
        #expect(throws: Problem.self) { try resolve(id: middle.id, target: middle.day, fromRail: true) }
        #expect(throws: Problem.self) { try resolve(id: middle.id, target: middle.day, visible: false) }
        #expect(throws: Problem.self) { try resolve(id: first.id, target: first.day) }
        #expect(throws: Problem.self) { try resolve(id: nil, target: first.day) }
    }

    @Test("移位不允许跨过其他段、产生自重叠或修改原估时")
    func boundaries() throws {
        #expect(throws: Problem.self) { try resolve(id: middle.id, target: last.day) }
        #expect(throws: Problem.self) { try resolve(id: middle.id, target: first.day, time: S.evening) }
        for invalid in [Int.zero, Int.min, Int.max, S.estimate] {
            #expect(throws: Problem.self) {
                try GridPartEdit(original: item, id: middle.id, day: middle.day, clock: middle.clock, duration: invalid)
            }
        }
        #expect(throws: Problem.self) {
            try GridPartEdit(original: item, id: UUID(), day: middle.day, clock: S.newStart)
        }
        let malformed = DayTimelineTimeProposal(item: item, targetDay: middle.day, targetClock: S.newStart,
            targetEstimatedMinutes: S.step, version: version, partID: middle.id, partMinutes: S.step)
        #expect(throws: Problem.self) { try GridPartEdit(malformed) }
    }

    @Test("拖动或拉伸后查找空档沿用落点和新时长，原任务仅作为核对基准")
    func alternateAnchor() throws {
        let page = DayTimelineLayout.build(date: middle.day, items: [item], catalog: nil)
        let block = try #require(page.timedBlocks.first)
        let duration = S.hour + S.step
        let change = block.proposal(day: first.day, version: version, start: S.newStart, duration: duration)
        let request = try GridPartEdit.alternative(change)
        let draft = try GridPartEdit.draft(for: request, settings: .init())
        let target = try #require(draft.rows.first { $0.id == middle.id }?.part)
        #expect(target.day == first.day && target.clock == S.newStart && target.minutes == duration)
        #expect(draft.suggestionAnchor == target)
        #expect(draft.rows.first?.part == first && draft.rows.last?.part == last)
        #expect(draft.original == item && draft.version == version && draft.changed)
        #expect(request.minutes == duration && request.item.estimatedMinutes == S.estimate)
        let preview = DayTimelineLayout.blockHeight(for: block, hourHeight: CGFloat(S.hour), preview: duration)
        #expect(preview == CGFloat(duration))
        #expect(block.resizeMinutes(delta: CGFloat(S.step), hourHeight: CGFloat(S.hour)) == duration)
        #expect(block.resizeMinutes(delta: .infinity, hourHeight: CGFloat(S.hour)) == S.hour)
        #expect(block.resizeMinutes(delta: .greatestFiniteMagnitude, hourHeight: CGFloat(S.hour)) == S.hour + S.hour)
    }

    @Test("冲突只查当前段，任务与会议交叠时长去重，确认后日历区间变化需再确认")
    func conflictReview() throws {
        let change = try #require(try resolve(id: middle.id, target: middle.day))
        let request = PlanRequest(version: version, restricted: false, filter: .init(scope: .week, focus: first.day),
            omniEnabled: false, projectDisplay: .automatic, calendarEnabled: true, calendarRevision: UUID(),
            zone: .current, today: first.day, timeline: true, backlog: .unscheduled)
        let untouched = PlanItem(title: S.other, planned: first.day, plannedClock: first.clock, estimatedMinutes: S.hour)
        let other = PlanItem(title: S.other, planned: middle.day, plannedClock: S.newStart, estimatedMinutes: S.step)
        let items = [item, untouched, other]
        let span = try GridPartEdit(change).moved.interval()
        let step = TimeInterval(S.step) * GanttSlotPlan.secondsPerMinute
        let busy = CalendarBusySpan(start: span.start, end: span.start.addingTimeInterval(step), isAllDay: false,
                                    title: S.privateTitle)
        let page = DayTimelineLayout.build(date: middle.day, items: [item, other], catalog: nil, busy: [busy, busy])
        let overlapsTask = page.timedBlocks.contains(where: \.overlapsVisibleTask)
        #expect(!overlapsTask)
        let colliding = PlanItem(title: S.other, planned: middle.day, plannedClock: middle.clock, estimatedMinutes: S.step)
        let crowded = DayTimelineLayout.build(date: middle.day, items: [item, other, colliding], catalog: nil)
        #expect(crowded.timedBlocks.filter(\.overlapsVisibleTask).map(\.item.id) == [item.id, colliding.id])
        let source = DayTimelineBlock.GridID(taskID: item.id, partID: middle.id)
        let overlap = page.overlapMinutes(excluding: source, start: S.newStart.totalMinutes, minutes: S.hour,
                                          calendarVisible: true, settings: .init())
        #expect(overlap == S.step)
        var check = PlannerTimeCheck(proposal: change, request: request)
        func evaluate(_ meeting: CalendarBusySpan) throws -> PlannerTimeCheck.Result {
            try check.evaluate(items: items, preferences: .init(), catalog: nil, dependencies: []) { range in
                #expect(range == span)
                return .init(status: .ready, spans: [meeting])
            }
        }
        let reviewed = try evaluate(busy)
        let warning = try #require(reviewed.notice)
        #expect(reviewed.partConflicts?.tasks == S.next)
        #expect(warning.contains(MeetingSchedule.warning) && !warning.contains(S.privateTitle))
        check.accepted = reviewed.partConflicts
        #expect(try evaluate(busy).notice == nil)
        let moved = CalendarBusySpan(start: span.end.addingTimeInterval(-step), end: span.end, isAllDay: false)
        #expect(try evaluate(moved).notice != nil)
    }

    @MainActor @Test("保存拉伸保留固定标记、第一段镜像和用时，过期提案不可重放")
    func persisted() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        let store = PlanStore(home: home)
        let original = PlanItem(title: S.title, estimatedMinutes: S.estimate)
        try store.save(original, replacing: nil)
        var pinned = middle
        pinned.schedulePinned = true
        let scheduled = try store.saveScheduleParts([first, pinned, last], for: original, version: store.generation,
                                                     reason: S.reason)
        let initial = try first.interval()
        let recorded = try store.recordWork(.init(kind: .manual, spans: [.init(start: initial.start, end: initial.end)]),
                                            for: scheduled, version: store.generation)
        let page = DayTimelineLayout.build(date: middle.day, items: [recorded], catalog: nil)
        let block = try #require(page.timedBlocks.first)
        let duration = middle.minutes + S.step
        let change = block.proposal(day: middle.day, version: store.generation, duration: duration)
        let saved = try GridPartEdit.commit(change, store: store)
        pinned.minutes = duration
        #expect(block.pinnedOnGrid && saved.scheduleParts == [first, pinned, last])
        #expect(saved.planned == first.day && saved.plannedClock == first.clock)
        #expect(saved.workLog == recorded.workLog && saved.actualSeconds == recorded.actualSeconds)
        #expect(saved.estimatedMinutes == S.estimate && saved.moves == recorded.moves)
        #expect(throws: Problem.self) { try GridPartEdit.commit(change, store: store) }
        #expect(PlanStore(home: home).items == [saved])
    }
}
