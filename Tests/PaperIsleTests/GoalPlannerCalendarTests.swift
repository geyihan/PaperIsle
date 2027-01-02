import Foundation
import Testing
@testable import PaperIsle

@Suite("Goal planner calendar subset")
struct GoalPlannerCalendarTests {
    @Test("Filters scheduled and unscheduled rows by goalTaskIDs and resets on nil")
    func goalSubsetAndReset() throws {
        let monday = try WeekPolicy.decode("2026-12-28")
        let scheduledA = PlanItem(title: "Scheduled A", planned: monday,
                                  plannedClock: .init(hour: 9, minute: 0), estimatedMinutes: 30)
        let scheduledB = PlanItem(title: "Scheduled B", planned: monday,
                                  plannedClock: .init(hour: 10, minute: 0), estimatedMinutes: 30)
        let unscheduledA = PlanItem(title: "Unscheduled A", estimatedMinutes: 30)
        let unscheduledB = PlanItem(title: "Unscheduled B", estimatedMinutes: 30)
        let items = [scheduledA, scheduledB, unscheduledA, unscheduledB]
        let base = PlanRequest(version: UUID(), restricted: false, filter: .init(scope: .week, focus: monday),
                               omniEnabled: false, projectDisplay: .automatic, calendarEnabled: false,
                               calendarRevision: UUID(), zone: .current, today: monday, timeline: true,
                               backlog: .unscheduled)

        var subsetRequest = base
        subsetRequest.goalTaskIDs = [scheduledA.id, unscheduledA.id]
        let subset = try PlanCalendarSnapshot(request: subsetRequest, items: items, preferences: .init(),
                                              libraries: [:], catalog: nil, dependencies: [],
                                              calendar: .init(status: .off))
        #expect(Set(subset.visibleRows.map(\.id)) == [scheduledA.id])
        #expect(Set(subset.visibleDays.flatMap(\.items).map(\.id)) == [scheduledA.id])
        #expect(Set(subset.backlog.map(\.id)) == [unscheduledA.id])
        #expect(subset.keyboardRows(timelineIDs: [scheduledA.id, scheduledB.id]).map(\.id) == [scheduledA.id])
        #expect(subset.projection.rows.count == 2)
        #expect(subset.unfinishedCount == 2)

        var emptyRequest = base
        emptyRequest.goalTaskIDs = []
        let empty = try PlanCalendarSnapshot(request: emptyRequest, items: items, preferences: .init(),
                                             libraries: [:], catalog: nil, dependencies: [],
                                             calendar: .init(status: .off))
        #expect(empty.visibleRows.isEmpty)
        #expect(empty.backlog.isEmpty)
        #expect(empty.backlogRemainders.isEmpty)
        #expect(empty.keyboardRows(timelineIDs: [scheduledA.id, scheduledB.id]).isEmpty)
        #expect(empty.projection.rows.count == 2)

        var resetRequest = base
        resetRequest.goalTaskIDs = nil
        let reset = try PlanCalendarSnapshot(request: resetRequest, items: items, preferences: .init(),
                                             libraries: [:], catalog: nil, dependencies: [],
                                             calendar: .init(status: .off))
        #expect(Set(reset.visibleRows.map(\.id)) == [scheduledA.id, scheduledB.id])
        #expect(Set(reset.backlog.map(\.id)) == [unscheduledA.id, unscheduledB.id])
        #expect(reset.keyboardRows(timelineIDs: [scheduledA.id, scheduledB.id]).count == 2)
    }
}
