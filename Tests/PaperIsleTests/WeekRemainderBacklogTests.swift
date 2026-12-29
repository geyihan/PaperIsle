import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("周待排栏与剩余时长补排")
struct WeekRemainderBacklogTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let spring = DateComponents(year: 2026, month: 3, day: 9)
        static let missingClock = PlanClock(hour: 2, minute: 30)
        static let pacific = "America/Los_Angeles"
        static let practice = "练习", reading = "阅读"
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let evening = PlanClock(hour: 19, minute: .zero)
        static let estimate = 180, recorded = 40, reserved = 60, gap = 80
        static let one = 1, seconds = TimeInterval(one)
    }
    private typealias S = Sample
    private let rail = UUID(), grid = UUID(), version = UUID()
    private let monday: Date, next: Date
    private let item: PlanItem

    init() throws {
        let day = try WeekPolicy.decode(S.monday)
        let after = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
        var sample = PlanItem(title: S.practice, estimatedMinutes: S.estimate, actualMinutes: S.recorded)
        try sample.setScheduleParts([.init(day: day, clock: S.morning, minutes: S.recorded),
                                     .init(day: after, clock: S.morning, minutes: S.reserved, schedulePinned: true)])
        item = sample
        monday = day
        next = after
    }

    private func listing(_ items: [PlanItem], at now: Date, source: PlanOrigin? = nil,
                         query: String = "") throws -> WeekBacklogModel.Listing {
        var filter = PlanFilter(scope: .week, focus: next)
        filter.source = source
        return try WeekBacklogModel.listing(in: items, weekStart: next, today: now, filter: .partial,
            query: query, catalog: nil, preferences: .init(), planFilter: filter)
    }

    @Test("旧时区的合法分段在新时区落入夏令时缺口，保留待核对行并正常显示其他任务")
    func changedZone() throws {
        var utc = PlanPolicy.calendar, pacific = PlanPolicy.calendar
        utc.timeZone = try #require(TimeZone(secondsFromGMT: .zero))
        pacific.timeZone = try #require(TimeZone(identifier: S.pacific))
        let stamp = try #require(utc.date(from: S.spring))
        var foreign = PlanItem(title: S.reading, estimatedMinutes: S.estimate)
        try foreign.setScheduleParts([.init(day: stamp, clock: S.missingClock, minutes: S.recorded)], calendar: utc)
        let slot = try #require(foreign.scheduleParts?.first)
        #expect(throws: Problem.self) { try slot.interval(calendar: pacific) }
        var local = PlanItem(title: S.practice, estimatedMinutes: S.estimate)
        try local.setScheduleParts([.init(day: next, clock: S.morning, minutes: S.reserved)], calendar: pacific)
        let report = try WeekBacklogModel.listing(in: [foreign, local], weekStart: monday, today: monday,
            filter: .partial, catalog: nil, preferences: .init(), planFilter: .init(scope: .week, focus: monday),
            calendar: pacific)
        #expect(Set(report.items.map(\.id)) == [foreign.id, local.id])
        #expect(report.remainders[foreign.id] == nil && report.remainders[local.id] != nil)
        try foreign.validate()
    }

    @Test("跨周分段和 Markdown 未估时各列一次，保留固定段且不重复扣减历史安排")
    func sharedBacklog() throws {
        var note = PlanItem(title: S.reading, origin: .markdown, key: .init(library: UUID(), document: UUID()),
                            markdown: .init(line: PlanArchivePolicy.firstPosition, text: S.reading, heading: nil))
        try note.setScheduleParts([.init(day: next, clock: S.evening, minutes: S.reserved)])
        var complete = item, covered = item, cancelled = item
        complete.id = UUID()
        complete.status = .done
        complete.completed = next
        covered.id = UUID()
        covered.estimatedMinutes = S.recorded + S.reserved
        cancelled.id = UUID()
        cancelled.status = .cancelled
        let inputs = [item, note, covered, complete, cancelled, PlanItem(title: S.practice)]
        let page = try listing(inputs, at: next)
        #expect(Set(page.items.map(\.id)) == [item.id, note.id])
        let detail = try #require(page.remainders[item.id])
        #expect(detail.actualSeconds == S.recorded * PlanWorkPolicy.secondsPerMinute)
        #expect(detail.futureMinutes == S.reserved && detail.gapMinutes == S.gap)
        #expect(WeekBacklogModel.canAppend(item, remainder: detail))
        let unknown = try #require(page.remainders[note.id])
        #expect(unknown.gapMinutes == nil && WeekBacklogModel.canAppend(note, remainder: unknown))
        #expect(try listing(inputs, at: next, source: .markdown).items == [note])
        #expect(try listing(inputs, at: next, query: S.practice).items == [item])
        #expect(try listing(inputs, at: next, source: .omniFocus).items.isEmpty)
        #expect(throws: Problem.self) { try listing([item, item], at: next) }
    }

    @Test("已有实耗的任务同样按时段边界刷新，执行期间不可追加，过时未做须核对原段")
    func boundaries() throws {
        let parts = try #require(item.scheduleParts)
        let future = try #require(parts.last).interval()
        var full = item
        full.estimatedMinutes = S.recorded + S.reserved
        let request = PlanRequest(version: version, restricted: false, filter: .init(scope: .week, focus: monday),
            omniEnabled: false, projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(),
            zone: .current, today: next, timeline: true, backlog: .partial)
        func snapshot(_ task: PlanItem, now: Date) throws -> PlanCalendarSnapshot {
            try PlanCalendarSnapshot(request: request, items: [task], preferences: .init(), libraries: [:], catalog: nil,
                                     dependencies: [], calendar: .init(status: .off), now: now)
        }
        let before = try snapshot(full, now: next)
        #expect(before.backlog.isEmpty && before.nextExecutionChange == future.start)
        let current = try snapshot(item, now: future.start.addingTimeInterval(S.seconds))
        let projection = try #require(current.backlogRemainders[item.id])
        #expect(projection.active && !WeekBacklogModel.canAppend(item, remainder: projection))
        #expect(current.nextExecutionChange == future.end)
        let ended = try snapshot(full, now: future.end)
        let gap = try #require(ended.backlogRemainders[full.id])
        #expect(!gap.active && gap.futureMinutes == .zero && gap.gapMinutes == S.reserved)
        #expect(!WeekBacklogModel.canAppend(full, remainder: gap))
    }

    @Test("拖动待补时长仅发送目标时刻给预览，原任务和首段保持不变")
    func drop() throws {
        let preview = try PlanRemainder(item: item, now: next)
        let slot = try WeekGridDrop(item: item, day: next, minute: S.evening.totalMinutes, catalog: nil,
                                    settings: .init(), remainder: preview, now: next)
        #expect(slot.minutes == S.gap)
        let collision = try WeekGridDrop(item: item, day: next, minute: S.morning.totalMinutes,
                                         catalog: nil, settings: .init(), remainder: preview, now: next)
        let column = DayTimelineLayout.build(date: next, items: [item], catalog: nil, busy: [])
        #expect(collision.warning(for: item, snapshot: column, calendarVisible: false) == .task)
        #expect(slot.warning(for: item, snapshot: column, calendarVisible: false) == nil)
        let original = PlanDragPayload(sessionID: rail, storeGeneration: version, taskID: item.id, fromBacklog: true)
        func resolve(_ payload: PlanDragPayload, minute: Int = S.evening.totalMinutes, hidden: Bool = false,
                     stale: Bool = false, now: Date? = nil) throws -> (item: PlanItem, start: Date) {
            let receipt = WeekGridDrop.Receipt(gridSession: grid, payload: payload, day: next, minute: minute, zone: .current)
            return try WeekGridDrop.resolveRemainder(receipt, gridSession: grid, backlogSession: rail,
                backlogItems: hidden ? [] : [item], visibleDates: [next], items: [item], version: stale ? UUID() : version,
                access: .init(catalog: nil, items: [item]), settings: .init(), displayed: preview, now: now ?? next)
        }
        let target = try resolve(original)
        #expect(target.item == item && target.start == slot.interval.start)
        let receipt = WeekGridDrop.Receipt(gridSession: grid, payload: original, day: next,
                                           minute: S.evening.totalMinutes, zone: .current)
        #expect(throws: Problem.self) {
            try WeekGridDrop.resolve(receipt, gridSession: grid, backlogSession: rail, backlogItems: [item],
                visibleTasks: [item.id], visibleDates: [next], items: [item], version: version,
                access: .init(catalog: nil, items: [item]), catalog: nil, settings: .init())
        }
        #expect(throws: Problem.self) { try resolve(original, hidden: true) }
        #expect(throws: Problem.self) { try resolve(original, stale: true) }
        #expect(throws: Problem.self) { try resolve(original, minute: S.evening.totalMinutes + S.one) }
        #expect(throws: Problem.self) { try resolve(original, now: target.start) }
        var forged = original
        forged.partID = item.scheduleParts?.first?.id
        #expect(throws: Problem.self) { try resolve(forged) }
        let gridPayload = PlanDragPayload(sessionID: grid, storeGeneration: version, taskID: item.id, fromBacklog: true)
        #expect(throws: Problem.self) { try resolve(gridPayload) }
    }
}
