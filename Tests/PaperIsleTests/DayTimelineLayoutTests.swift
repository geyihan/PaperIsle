import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("日视图时间轴排布、吸附与时间块保存")
struct DayTimelineLayoutTests {
    private let calendar = PlanPolicy.calendar
    private let today: Date

    init() throws {
        today = try WeekPolicy.decode("2026-12-28")
    }

    @Test("本地全天截止在当天不误报超期，跨夜和精确时刻按实际结束时间判断")
    func allDayResolution() throws {
        enum Sample {
            static let morning = PlanClock(hour: 9, minute: .zero)
            static let night = PlanClock(hour: 23, minute: 30)
            static let length = PlanClock.minutesPerHour
        }
        func flagged(_ clock: PlanClock, due: Date) throws -> Bool {
            let item = PlanItem(title: "练习", planned: today, due: due, plannedClock: clock, estimatedMinutes: Sample.length)
            let page = DayTimelineLayout.build(date: today, items: [item], catalog: nil)
            guard let block = page.timedBlocks.first else { throw PlanPolicy.invalid }
            return block.exceedsDue
        }
        #expect(try !flagged(Sample.morning, due: today))
        #expect(try flagged(Sample.night, due: today))
        let exact = try #require(Sample.morning.exactDate(on: today))
        #expect(try flagged(Sample.morning, due: exact))
    }

    @Test("夏令时切换日的日程和任务使用同一当地时刻坐标")
    func daylightSavingGrid() throws {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        for (month, day) in [(3, 8), (11, 1)] {
            let start = try #require(local.date(from: DateComponents(year: 2026, month: month, day: day, hour: 9)))
            let meeting = CalendarBusySpan(start: start, end: start.addingTimeInterval(3600), isAllDay: false)
            let task = PlanItem(title: "计划", planned: local.startOfDay(for: start),
                                plannedClock: .init(hour: 9, minute: 0), estimatedMinutes: 30)
            let snapshot = DayTimelineLayout.build(date: start, items: [task], catalog: nil, busy: [meeting], calendar: local)
            let block = try #require(snapshot.meetingBlocks.first)
            #expect(block.startMinute == 540 && block.endMinute == 600)
            #expect(snapshot.timedBlocks.first?.startMinute == block.startMinute)
            #expect(snapshot.timedBlocks.first?.overlappingMeetings.count == 1)
        }
    }

    @Test("高密度匿名日程只保留汇总，相邻与全天日程不误报")
    func denseCalendars() throws {
        let start = try instant(9), end = try instant(10)
        let span = CalendarBusySpan(start: start, end: end, isAllDay: false)
        let count = GanttSlotPlan.maxEvents
        var events = Array(repeating: span, count: count)
        events.append(.init(start: try instant(8), end: start, isAllDay: false))
        events.append(.init(start: end, end: try instant(11), isAllDay: false))
        events.append(.init(start: start, end: end, isAllDay: true))
        let task = PlanItem(title: "日程", planned: today, plannedClock: .init(hour: 9, minute: 0), estimatedMinutes: 60)
        let snap = DayTimelineLayout.build(date: today, items: [task], catalog: nil, busy: events)
        let block = try #require(snap.timedBlocks.first)
        #expect(block.overlappingMeetings == ["\(count) 项日历日程"])
        #expect(snap.meetingBlocks.count == count + 2)
    }

    private func instant(_ hour: Int, _ minute: Int = 0) throws -> Date {
        try #require(calendar.date(bySettingHour: hour, minute: minute, second: 0, of: today))
    }

    private func isolated(_ run: @MainActor (PlanStore) throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try await MainActor.run { try run(PlanStore(home: root)) }
    }

    @Test("重叠时间块按连通簇贪心分列，无时刻任务保留在未定时区不强塞 00:00")
    func overlapColumnPackingAndUntimedSeparation() throws {
        let a = PlanItem(title: "A", planned: today, plannedClock: .init(hour: 9, minute: 0), estimatedMinutes: 90)
        let b = PlanItem(title: "B", planned: today, plannedClock: .init(hour: 10, minute: 0), estimatedMinutes: 60)
        let c = PlanItem(title: "C", planned: today, plannedClock: .init(hour: 10, minute: 30), estimatedMinutes: 60)
        let d = PlanItem(title: "D", planned: today, plannedClock: .init(hour: 14, minute: 0), estimatedMinutes: 45)
        let untimed = PlanItem(title: "未定时刻", planned: today)

        let meeting = CalendarBusySpan(start: try instant(9, 30), end: try instant(10, 0), isAllDay: false, title: "评审会")
        let adjacent = CalendarBusySpan(start: try instant(14, 45), end: try instant(15, 30), isAllDay: false, title: "周会")

        let snap = DayTimelineLayout.build(
            date: today, items: [a, b, c, d, untimed], catalog: nil,
            busy: [meeting, adjacent], calendar: calendar
        )
        #expect(snap.untimedItems.map(\.id) == [untimed.id])
        #expect(snap.timedBlocks.count == 4)

        let blockA = try #require(snap.timedBlocks.first { $0.id == a.id })
        let blockB = try #require(snap.timedBlocks.first { $0.id == b.id })
        let blockC = try #require(snap.timedBlocks.first { $0.id == c.id })
        let blockD = try #require(snap.timedBlocks.first { $0.id == d.id })

        // Cluster {A, B, C} needs 2 columns (C reuses A's column at 10:30).
        #expect(blockA.columnCount == 2 && blockB.columnCount == 2 && blockC.columnCount == 2)
        #expect(blockA.column == 0 && blockB.column == 1 && blockC.column == 0)
        // Cluster {D} is independent and takes full width (1 column).
        #expect(blockD.columnCount == 1 && blockD.column == 0)
        // Meeting overlaps A only; adjacent meeting at 14:45 does NOT conflict with D (14:00–14:45).
        #expect(blockA.overlappingMeetings == ["评审会"])
        #expect(blockD.overlappingMeetings.isEmpty)
    }

    @Test("15 分钟吸附与底边拉伸严格限制在当日 24:00 内，拒绝超截止时刻并保留同日改期额度")
    func snappingClampingAndTimeBlockUndo() async throws {
        // 60 pt/h -> 9.5 hours = 570 pt -> 09:30 (570 min)
        #expect(DayTimelineLayout.snappedMinute(forY: 570, hourHeight: 60) == 570)
        #expect(DayTimelineLayout.snappedMinute(forY: -50, hourHeight: 60) == 0)
        #expect(DayTimelineLayout.snappedMinute(forY: 2000, hourHeight: 60) == 1425)

        // Minimum duration 15m; never extends past 24:00 (1440m).
        #expect(DayTimelineLayout.snappedDuration(deltaY: -200, initialMinutes: 30, startMinute: 600, hourHeight: 60) == 15)
        #expect(DayTimelineLayout.snappedDuration(deltaY: 500, initialMinutes: 60, startMinute: 1380, hourHeight: 60) == 60)

        try await isolated { store in
            let dueAtNoon = try instant(12, 0)
            let item = PlanItem(title: "提交方案", planned: today, due: dueAtNoon, estimatedMinutes: 30)
            try store.save(item, replacing: nil)
            let saved = try #require(store.items.first)

            // Clock past due time must be rejected.
            #expect(throws: Problem.self) {
                _ = try store.updateTimeBlock(saved, day: today, clock: .init(hour: 13, minute: 0),
                                              estimatedMinutes: 60, reason: "", version: store.generation)
            }

            // Same-day clock & duration update succeeds without adding a PlanMove entry, and undoes cleanly.
            let token = try store.updateTimeBlock(saved, day: today, clock: .init(hour: 10, minute: 15),
                                                  estimatedMinutes: 60, reason: "", version: store.generation)
            let updated = try #require(store.items.first)
            #expect(updated.plannedClock == PlanClock(hour: 10, minute: 15))
            #expect(updated.estimatedMinutes == 60)
            #expect(updated.moves.isEmpty)

            try store.undoQuickMove(token)
            let restored = try #require(store.items.first)
            #expect(restored.plannedClock == nil && restored.estimatedMinutes == 30)
        }
    }
}
