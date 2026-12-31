import Foundation
import Testing
@testable import PaperIsle

@Suite("看板投入与第二象限下次安排")
struct PlanNextStepTests {
    private enum F {
        static let title = "练习", monday = "2026-06-08"
        static let hour = PlanClock.minutesPerHour, half = PlanCapacitySettings.defaultBlock
        static let estimate = hour + hour, halfUsed = 0.5, full = 1.0
        static let clock = PlanClock(hour: 10, minute: .zero)
        static let halfSeconds = TimeInterval(half * PlanWorkPolicy.secondsPerMinute)
        static let second: TimeInterval = 1
    }

    private let day: Date, next: Date, start: Date

    init() throws {
        let monday = try WeekPolicy.decode(F.monday)
        day = monday
        start = try #require(F.clock.exactDate(on: monday))
        next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: monday))
    }

    @Test func splitProgressUsesSingleLogAcrossWeeksAndKeepsPins() throws {
        var item = PlanItem(title: F.title, estimatedMinutes: F.estimate)
        let session = PlanWorkSession(kind: .manual, spans: [
            .init(start: day.addingTimeInterval(-F.halfSeconds), end: day.addingTimeInterval(F.halfSeconds))
        ])
        try item.recordWork(session)
        try item.recordWork(session)
        let past = PlanSchedulePart(day: day, clock: F.clock, minutes: F.half)
        let future = PlanSchedulePart(day: next, clock: F.clock, minutes: F.half, schedulePinned: true)
        try item.setScheduleParts([past, future])
        let end = try past.interval().end
        let before = try #require(PlanNextStep(item: item, now: day.addingTimeInterval(F.halfSeconds)))
        #expect(before.nextStart == start && before.gapMinutes == .zero && before.action == nil)
        let active = try #require(PlanNextStep(item: item, now: start))
        #expect(active.active && active.action == nil && !active.needsScheduleReview)
        let after = try #require(PlanNextStep(item: item, now: end))
        #expect(after.nextStart == F.clock.exactDate(on: next) && after.action == .append)
        #expect(after.progress == F.halfUsed && after.remainingMinutes == F.hour && after.gapMinutes == F.half)
        #expect(after.actualSeconds == F.hour * PlanWorkPolicy.secondsPerMinute)
        #expect(PlanNextStep(item: item, now: end) == after && item.scheduleParts == [past, future])
    }

    @Test func noRoomForMissedReservationAndUnknownEstimate() throws {
        var item = PlanItem(title: F.title, estimatedMinutes: F.hour)
        let past = PlanSchedulePart(day: day, clock: F.clock, minutes: F.hour)
        try item.setScheduleParts([past])
        let covered = try #require(PlanNextStep(item: item, now: next))
        #expect(covered.gapMinutes == F.hour && covered.action == nil && covered.actualSeconds == .zero)
        #expect(covered.needsScheduleReview)
        item.estimatedMinutes = nil
        let unknown = try #require(PlanNextStep(item: item, now: next))
        #expect(unknown.gapMinutes == nil && unknown.action == nil && unknown.progress == nil)
        #expect(unknown.needsScheduleReview)
    }

    @Test func datedEffortOnlyAndMidnightBoundary() throws {
        var item = PlanItem(title: F.title, actualMinutes: F.half)
        let nextWeek = try #require(PlanPolicy.calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: day))
        let previous = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.prior, to: nextWeek))
        let undated = try #require(PlanNextStep(item: item, now: nextWeek))
        #expect(undated.idleDays == nil && undated.progress == nil && undated.action == .schedule)
        try item.recordWork(.init(kind: .manual, spans: [.init(start: next.addingTimeInterval(-F.halfSeconds), end: next)]))
        try item.recordWork(.init(kind: .manual, spans: [.init(start: day.addingTimeInterval(-F.halfSeconds), end: day)]))
        #expect(PlanNextStep(item: item, now: previous)?.idleDays == nil)
        #expect(PlanNextStep(item: item, now: nextWeek)?.idleDays == PlanPolicy.weekDays)
    }

    @Test func singleReservationAndInheritedDateSuppressSecondSchedule() throws {
        var item = PlanItem(title: F.title, planned: day, estimatedMinutes: F.half)
        let onDay = try #require(PlanNextStep(item: item, now: start))
        #expect(onDay.nextStart == day && !onDay.nextHasTime && onDay.action == nil)
        item.plannedClock = F.clock
        let upcoming = try #require(PlanNextStep(item: item, now: start.addingTimeInterval(-F.second)))
        #expect(upcoming.nextStart == start && upcoming.nextHasTime && upcoming.action == nil)
        let current = try #require(PlanNextStep(item: item, now: start))
        #expect(current.active && current.action == nil)
        #expect(PlanNextStep(item: item, now: next)?.action == .schedule)
        item.schedulePinned = true
        #expect(PlanNextStep(item: item, now: next)?.action == nil)
        let schedule = OmniPlanSchedule(day: next, time: nil, inherited: true)
        let inherited = try #require(PlanNextStep(item: PlanItem(title: F.title), now: day, schedule: schedule))
        #expect(inherited.nextStart == next && inherited.action == nil && !inherited.unscheduled)
    }

    @Test func quadrantShowsExistingReservationOutsideSecondQuadrant() throws {
        let item = PlanItem(title: F.title, planned: day, plannedClock: F.clock, estimatedMinutes: F.half)
        let step = try #require(PlanNextStep(item: item, now: start.addingTimeInterval(-F.second)))
        #expect(PlanQuadrantUI.showsNextStep(.q1, step))
        #expect(PlanQuadrantUI.showsNextStep(.q2, step))

        let unscheduled = try #require(PlanNextStep(item: PlanItem(title: F.title), now: day))
        #expect(!PlanQuadrantUI.showsNextStep(.q1, unscheduled))
        #expect(PlanQuadrantUI.showsNextStep(.q2, unscheduled))
    }

    @Test func exhaustedAndInvalidInputs() throws {
        var item = PlanItem(title: F.title, estimatedMinutes: F.half, actualMinutes: F.hour)
        let spent = try #require(PlanNextStep(item: item, now: day))
        #expect(spent.progress == F.full && spent.action == nil && spent.remainingMinutes == .zero)
        #expect(PlanNextStep(item: item, now: Date(timeIntervalSince1970: .nan)) == nil)
        item.estimatedMinutes = .zero
        #expect(PlanNextStep(item: item, now: day) == nil)
        #expect(PlanNextStep(item: PlanItem(title: F.title, status: .done, completed: day), now: next) == nil)
        #expect(PlanNextStep(item: PlanItem(title: F.title, status: .cancelled), now: next) == nil)
    }
}
