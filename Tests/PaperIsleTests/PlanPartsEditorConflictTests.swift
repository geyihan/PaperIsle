import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("分段排期保存前冲突核对")
struct PlanPartsEditorConflictTests {
    private enum Fixture {
        static let day = PlanPolicy.calendar.startOfDay(for: ActionFixture.now)
        static let first = PlanClock(hour: 9, minute: .zero)
        static let gap = PlanClock(hour: 10, minute: .zero)
        static let last = PlanClock(hour: 11, minute: .zero)
        static let hour = PlanClock.minutesPerHour
        static let budget = hour * 3
        static let original = PlanItem(title: "学习计划", planned: day, plannedClock: first, estimatedMinutes: budget)

        static func part(_ time: PlanClock, on date: Date = day) -> PlanSchedulePart {
            PlanSchedulePart(day: date, clock: time, minutes: hour)
        }

        static var draft: [PlanSchedulePart] { [part(first), part(last)] }
    }
    private typealias F = Fixture

    private func check(_ draft: [PlanSchedulePart] = F.draft, others: [PlanItem] = [],
                       status: CalendarBusyFeed.Status = .off,
                       busy: [CalendarBusySpan] = []) throws -> PlanPartsEditorConflicts {
        try PlanPartsEditorConflicts.check(original: F.original, parts: draft, version: UUID(),
            items: [F.original] + others, preferences: .init(), catalog: nil, dependencies: [],
            omniEnabled: false, calendarEnabled: status != .off) { range in
                #expect(status != .off)
                let matches = busy.compactMap { event -> CalendarBusySpan? in
                    let start = max(event.start, range.start), end = min(event.end, range.end)
                    guard start < end else { return nil }
                    return CalendarBusySpan(start: start, end: end, isAllDay: event.isAllDay,
                                            displayOnly: event.displayOnly)
                }
                return .init(status: status, spans: matches)
            }
    }

    @Test func countsTasksOnceEvenWhenSeveralPairsOverlap() throws {
        var split = PlanItem(title: "练习", estimatedMinutes: F.budget)
        try split.setScheduleParts(F.draft)
        let single = PlanItem(title: "会议准备", planned: F.day, plannedClock: F.last, estimatedMinutes: F.hour)
        let result = try check(others: [split, single])
        #expect(result.tasks == 2)
        #expect(!result.calendar && !result.incomplete)
    }

    @Test func checksLaterPartWithoutFillingGapWithTheEstimate() throws {
        var split = PlanItem(title: "分段阅读", estimatedMinutes: F.budget)
        try split.setScheduleParts(F.draft)
        #expect(try check([F.part(F.last)], others: [split]).tasks == 1)
        #expect(try check([F.part(F.gap)], others: [split]).tasks == 0)
    }

    @Test func skipsOwnReservationAndClosedTasks() throws {
        let finished = PlanItem(title: "完成", status: .done, planned: F.day, completed: F.day, plannedClock: F.first)
        let cancelled = PlanItem(title: "取消", status: .cancelled, planned: F.day, plannedClock: F.last)
        let adjacent = PlanItem(title: "间隔", planned: F.day, plannedClock: F.gap, estimatedMinutes: F.hour)
        #expect(try check(others: [finished, cancelled, adjacent]).tasks == 0)
    }

    @Test func checksEachScheduledDayAndSkipsInterveningDay() throws {
        let middle = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: F.day)?.end)
        let final = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: middle)?.end)
        let later = F.part(F.last, on: final)
        let draft = [F.part(F.first), later]
        let event = try F.part(F.first, on: middle).interval()
        let gap = CalendarBusySpan(start: event.start, end: event.end, isAllDay: false)
        let between = PlanItem(title: "中间日", planned: middle, plannedClock: F.first)
        let free = try check(draft, others: [between], status: .ready, busy: [gap])
        #expect(free.tasks == 0 && !free.calendar && !free.incomplete)
        let blocked = try later.interval()
        let meeting = CalendarBusySpan(start: blocked.start, end: blocked.end, isAllDay: false)
        let conflict = try check(draft, status: .ready, busy: [gap, meeting])
        #expect(conflict.calendar && !conflict.incomplete)
    }

    @Test func calendarFiltersAndIncompleteDataRemainIndependent() throws {
        let span = try F.part(F.last).interval()
        let gap = try F.part(F.gap).interval()
        let adjacent = CalendarBusySpan(start: gap.start, end: gap.end, isAllDay: false)
        let shown = CalendarBusySpan(start: span.start, end: span.end, isAllDay: false, displayOnly: true)
        let allDay = CalendarBusySpan(start: span.start, end: span.end, isAllDay: true)
        let ignored = try check(status: .ready, busy: [shown, allDay, adjacent])
        #expect(!ignored.calendar && !ignored.incomplete)
        let busy = CalendarBusySpan(start: span.start, end: span.end, isAllDay: false)
        let partial = try check(status: .partial, busy: [busy])
        #expect(partial.calendar && partial.incomplete)
        let denied = try check(status: .denied)
        #expect(!denied.calendar && denied.incomplete)
    }

    @Test func rejectsOutOfRangeBusySpanWithoutReportingFalseConflict() throws {
        let first = try F.part(F.first).interval()
        let last = try F.part(F.last).interval()
        let result = try PlanPartsEditorConflicts.check(original: F.original, parts: F.draft, version: UUID(),
            items: [F.original], preferences: .init(), catalog: nil, dependencies: [],
            omniEnabled: false, calendarEnabled: true) { range in
                #expect(range.start == first.start && range.end == last.end)
                let invalid = CalendarBusySpan(start: F.day, end: range.end, isAllDay: false)
                return .init(status: .ready, spans: [invalid])
            }
        #expect(!result.calendar && result.incomplete)
    }

    @Test func onlyExistingPartsCanBeCleared() throws {
        #expect(throws: Problem.self) { try check([]) }
        var existing = F.original
        try existing.setScheduleParts(F.draft)
        let result = try PlanPartsEditorConflicts.check(original: existing, parts: [], version: UUID(),
            items: [existing], preferences: .init(), catalog: nil, dependencies: [],
            omniEnabled: false, calendarEnabled: true) { _ in
                Issue.record("清空已有分段时不应查询日历。")
                return .init(status: .ready)
            }
        #expect(result.tasks == 0 && !result.calendar && !result.incomplete)
    }

    @Test func rejectsInvalidDraftBeforeReadingCalendar() {
        let invalid = PlanSchedulePart(day: F.day, clock: F.first, minutes: .zero)
        #expect(throws: Problem.self) {
            try PlanPartsEditorConflicts.check(original: F.original, parts: [invalid], version: UUID(),
                items: [F.original], preferences: .init(), catalog: nil, dependencies: [],
                omniEnabled: false, calendarEnabled: true) { _ in
                    Issue.record("分段无效时不应查询日历。")
                    return .init(status: .ready)
                }
        }
    }
}
