import Foundation
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
struct TaskBoardCycleSelectionTests {
    @Test func selectableCyclesIncludesEditableAndExcludesReviewAndArchived() throws {
        let calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)
        let beforeStart = try #require(
            calendar.date(from: DateComponents(calendar: calendar, timeZone: utc, year: 2027, month: 1, day: 1, hour: 12))
        )
        let duringWeek = try #require(
            calendar.date(from: DateComponents(calendar: calendar, timeZone: utc, year: 2027, month: 1, day: 6, hour: 12))
        )

        let draft = GoalCycle(title: "测试草稿", startWeekKey: "2027-01-04", status: .draft)
        let scheduled = GoalCycle(title: "测试待开始", startWeekKey: "2027-01-04", status: .scheduled)
        let active = GoalCycle(title: "测试进行中", startWeekKey: "2027-01-04", status: .active)
        let pendingReview = GoalCycle(title: "测试待复盘", startWeekKey: "2027-01-04", status: .pendingReview)
        let archived = GoalCycle(title: "测试已归档", startWeekKey: "2027-01-04", status: .archived)

        let result = TaskBoardView.selectableCycles(
            [draft, scheduled, active, pendingReview, archived],
            at: duringWeek
        )
        #expect(result.map(\.id) == [draft.id, scheduled.id, active.id])

        let beforeStartResult = TaskBoardView.selectableCycles(
            [scheduled, draft, pendingReview, archived],
            at: beforeStart
        )
        #expect(beforeStartResult.map(\.id) == [scheduled.id, draft.id])
        #expect(TaskBoardView.selectableCycles([], at: duringWeek).isEmpty)
    }
}
