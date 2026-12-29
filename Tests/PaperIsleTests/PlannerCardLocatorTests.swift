import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite
struct PlannerCardLocatorTests {
    private func makeDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) throws -> Date {
        try #require(PlanPolicy.calendar.date(
            from: DateComponents(year: year, month: month, day: day, hour: hour)
        ))
    }

    private func makeCard(
        title: String = "Sample task",
        status: PlanStatus = .todo,
        planned: Date? = nil,
        due: Date? = nil,
        completed: Date? = nil,
        deadline: Date? = nil,
        explicitEnd: Date? = nil
    ) -> TaskBoardScope.Card {
        let item = PlanItem(title: title, status: status, planned: planned, completed: completed, due: due)
        return TaskBoardScope.Card(
            item: item,
            parent: nil,
            action: nil,
            deadline: deadline,
            execution: item.status,
            explicitEnd: explicitEnd
        )
    }

    @Test
    func keepsPreferredPeriodAndResetsSubsetWhenVisible() throws {
        let now = try makeDate(2026, 5, 11, hour: 10)
        let planned = try makeDate(2026, 5, 12)
        let preferred = TaskBoardPeriod(unit: .week, focus: try makeDate(2026, 5, 11), subset: .overdue)
        let card = makeCard(planned: planned)

        let resolved = try #require(PlannerCardLocator.period(for: card, preferred: preferred, now: now))

        #expect(resolved.unit == .week)
        #expect(resolved.focus == preferred.focus)
        #expect(resolved.subset == .period)
        #expect(resolved.metrics(for: card, now: now).inPeriod)
    }

    @Test
    func prefersPlannedOverDeadlineAndPreservesUnit() throws {
        let now = try makeDate(2026, 5, 4, hour: 9)
        let planned = try makeDate(2026, 5, 20)
        let deadline = try makeDate(2026, 5, 25)
        let preferred = TaskBoardPeriod(unit: .week, focus: try makeDate(2026, 5, 4), subset: .period)
        let card = makeCard(planned: planned, deadline: deadline)

        let resolved = try #require(PlannerCardLocator.period(for: card, preferred: preferred, now: now))

        #expect(resolved.unit == .week)
        #expect(resolved.subset == .period)
        #expect(resolved.contains(planned))
        #expect(resolved.metrics(for: card, now: now).inPeriod)
    }

    @Test
    func keepsDayInsideExplicitSpanAndResetsSubset() throws {
        let now = try makeDate(2026, 5, 12, hour: 9)
        let preferred = TaskBoardPeriod(unit: .day, focus: try makeDate(2026, 5, 12), subset: .doing)
        let card = makeCard(planned: try makeDate(2026, 5, 10), explicitEnd: try makeDate(2026, 5, 13))

        let resolved = try #require(PlannerCardLocator.period(for: card, preferred: preferred, now: now))

        #expect(resolved == TaskBoardPeriod(unit: .day, focus: preferred.focus, subset: .period))
        #expect(resolved.metrics(for: card, now: now).inPeriod)
    }

    @Test
    func usesDeadlineWhenNoScheduleExists() throws {
        let now = try makeDate(2026, 5, 1, hour: 9)
        let deadline = try makeDate(2026, 5, 18)
        let preferred = TaskBoardPeriod(unit: .month, focus: try makeDate(2026, 4, 15), subset: .period)
        let card = makeCard(deadline: deadline)

        let resolved = try #require(PlannerCardLocator.period(for: card, preferred: preferred, now: now))

        #expect(resolved.unit == .month)
        #expect(resolved.subset == .period)
        #expect(resolved.contains(deadline))
        #expect(resolved.metrics(for: card, now: now).inPeriod)
    }

    @Test
    func fallsBackToUnscheduledSubsetWhenNoScheduleOrDeadline() throws {
        let now = try makeDate(2026, 5, 10, hour: 9)
        let preferred = TaskBoardPeriod(unit: .week, focus: try makeDate(2026, 5, 10), subset: .period)
        let card = makeCard()

        let resolved = try #require(PlannerCardLocator.period(for: card, preferred: preferred, now: now))

        #expect(resolved.unit == .week)
        #expect(resolved.focus == preferred.focus)
        #expect(resolved.subset == .unscheduled)
        #expect(resolved.metrics(for: card, now: now).unscheduled)
    }

    @Test
    func usesActualCompletionDateForFinishedTask() throws {
        let now = try makeDate(2026, 5, 10, hour: 18)
        let completed = try makeDate(2026, 5, 8, hour: 14)
        let preferred = TaskBoardPeriod(unit: .day, focus: try makeDate(2026, 5, 10), subset: .done)
        let card = makeCard(
            status: .done,
            planned: try makeDate(2026, 5, 1),
            completed: completed,
            deadline: try makeDate(2026, 5, 15)
        )

        let resolved = try #require(PlannerCardLocator.period(for: card, preferred: preferred, now: now))

        #expect(resolved.unit == .day)
        #expect(resolved.subset == .period)
        #expect(resolved.contains(completed))
        #expect(resolved.metrics(for: card, now: now).inPeriod)
    }

    @Test
    func keepsFinishedTaskInPreferredPeriodAndResetsSubset() throws {
        let now = try makeDate(2026, 5, 10, hour: 18)
        let completed = try makeDate(2026, 5, 10, hour: 9)
        let preferred = TaskBoardPeriod(unit: .week, focus: try makeDate(2026, 5, 9), subset: .done)
        let card = makeCard(status: .done, completed: completed)

        let resolved = try #require(PlannerCardLocator.period(for: card, preferred: preferred, now: now))

        #expect(resolved.unit == .week)
        #expect(resolved.focus == preferred.focus)
        #expect(resolved.subset == .period)
        #expect(resolved.metrics(for: card, now: now).inPeriod)
    }

    @Test
    func failsClosedForFinishedTaskWithoutValidPastCompletion() throws {
        let now = try makeDate(2026, 5, 10, hour: 12)
        let preferred = TaskBoardPeriod(unit: .day, focus: try makeDate(2026, 5, 10), subset: .period)
        let planned = try makeDate(2026, 5, 10)
        let deadline = try makeDate(2026, 5, 12)

        let missingCompletion = makeCard(status: .done, planned: planned, deadline: deadline)
        let futureCompletion = makeCard(
            status: .done,
            planned: planned,
            completed: try makeDate(2026, 5, 10, hour: 13),
            deadline: deadline
        )
        let invalidCompletion = makeCard(
            status: .done,
            planned: planned,
            completed: .distantPast,
            deadline: deadline
        )

        #expect(PlannerCardLocator.period(for: missingCompletion, preferred: preferred, now: now) == nil)
        #expect(PlannerCardLocator.period(for: futureCompletion, preferred: preferred, now: now) == nil)
        #expect(PlannerCardLocator.period(for: invalidCompletion, preferred: preferred, now: now) == nil)
    }

    @Test
    func failsClosedForInvalidDatesZeroIntervalAndInvertedSpan() throws {
        let now = try makeDate(2026, 5, 10, hour: 12)
        let validPreferred = TaskBoardPeriod(unit: .day, focus: try makeDate(2026, 5, 10), subset: .period)
        let zeroIntervalPreferred = TaskBoardPeriod(unit: .day, focus: .distantPast, subset: .period)
        let validCard = makeCard(planned: try makeDate(2026, 5, 10))

        let invalidPlanned = makeCard(planned: .distantPast, deadline: try makeDate(2026, 5, 12))
        let invalidDeadline = makeCard(deadline: .distantFuture)
        let invalidExplicitEnd = makeCard(planned: try makeDate(2026, 5, 10), explicitEnd: .distantFuture)
        let invertedSpan = makeCard(planned: try makeDate(2026, 5, 10), explicitEnd: try makeDate(2026, 5, 8))

        #expect(zeroIntervalPreferred.interval.duration == .zero)
        #expect(PlannerCardLocator.period(for: validCard, preferred: validPreferred, now: .distantFuture) == nil)
        #expect(PlannerCardLocator.period(for: validCard, preferred: zeroIntervalPreferred, now: now) == nil)
        #expect(PlannerCardLocator.period(for: invalidPlanned, preferred: validPreferred, now: now) == nil)
        #expect(PlannerCardLocator.period(for: invalidDeadline, preferred: validPreferred, now: now) == nil)
        #expect(PlannerCardLocator.period(for: invalidExplicitEnd, preferred: validPreferred, now: now) == nil)
        #expect(PlannerCardLocator.period(for: invertedSpan, preferred: validPreferred, now: now) == nil)
    }
}
