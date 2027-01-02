import Foundation
import Testing
import IslePlanning
@testable import PaperIsle

@MainActor
@Suite
struct GoalRoadmapNavigationTests {
    @Test
    func syncGridNavigationUpdatesToTargetExecutionWeek() throws {
        let cycle = GoalCycle(title: "示例", timeZoneID: "Asia/Shanghai", startWeekKey: "2027-01-04", status: .scheduled)
        let execWeeks = try GoalCycleCalendar.windows(for: cycle).filter { !$0.isReviewWeek }
        let first = try #require(execWeeks.first)
        let target = try #require(execWeeks.dropFirst().first)
        let nav = GoalsNavigationState()
        nav.selectedCycleID = UUID()
        nav.selectedWeekIndex = first.index

        let updated = GoalsNavigationState.syncGridNavigation(for: target.start, cycle: cycle, nav: nav)

        #expect(updated)
        #expect(nav.selectedCycleID == cycle.id)
        #expect(nav.selectedWeekIndex == target.index)
    }

    @Test
    func syncGridNavigationPreservesStateOutsideCycle() throws {
        let cycle = GoalCycle(title: "示例", timeZoneID: "Asia/Shanghai", startWeekKey: "2027-01-04", status: .scheduled)
        let earliestStart = try #require(try GoalCycleCalendar.windows(for: cycle).map(\.start).min())
        let nav = GoalsNavigationState()
        let previousCycleID = UUID()
        nav.selectedCycleID = previousCycleID
        nav.selectedWeekIndex = 3

        let updated = GoalsNavigationState.syncGridNavigation(for: earliestStart.addingTimeInterval(-86_400), cycle: cycle, nav: nav)

        #expect(!updated)
        #expect(nav.selectedCycleID == previousCycleID)
        #expect(nav.selectedWeekIndex == 3)
    }
}
