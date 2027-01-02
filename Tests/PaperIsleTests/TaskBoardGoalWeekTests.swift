import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

struct TaskBoardGoalWeekTests {
    @Test("候选周筛选区分所有周、未定周、具体周与跟随日期")
    func weekScopesFilterLinksAndUnscheduledVisibility() throws {
        let goal = UUID()
        let cycle = UUID()
        let unassigned = PlanItem(title: "未定周")
        let weekOne = PlanItem(title: "第一周")
        let weekTwo = PlanItem(title: "第二周")
        let other = PlanItem(title: "无关任务")
        let items = [unassigned, weekOne, weekTwo, other]
        let links = [
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: unassigned.id,
                         reviewIdentity: unassigned.reviewIdentity, origin: .local, candidateWeekIndex: nil),
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: weekOne.id,
                         reviewIdentity: weekOne.reviewIdentity, origin: .local, candidateWeekIndex: 1),
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: weekTwo.id,
                         reviewIdentity: weekTwo.reviewIdentity, origin: .local, candidateWeekIndex: 2)
        ]
        let now = Date.now
        let scope = try TaskBoardScope(items: items, catalog: nil, version: UUID(), enabled: false, now: now)
        let workScope = try PlanWorkScope().resolve(catalog: nil)

        func project(_ weekScope: TaskBoardProjection.WeekScope,
                     period: TaskBoardPeriod? = nil) throws -> TaskBoardProjection {
            let filter = try TaskBoardProjection.GoalFilter(
                goalID: goal, links: links, items: items, scope: workScope,
                omniEnabled: false, mountedLibraries: [], weekScope: weekScope)
            return try TaskBoardProjection(scope: scope, state: .init(), period: period ?? .init(focus: now), goalFilter: filter)
        }

        let defaultFilter = try TaskBoardProjection.GoalFilter(
            goalID: goal, links: links, items: items, scope: workScope,
            omniEnabled: false, mountedLibraries: [])
        #expect(defaultFilter.weekScope == .calendar)

        let allBoard = try project(.all)
        let allIDs: Set<UUID> = [unassigned.reviewIdentity, weekOne.reviewIdentity, weekTwo.reviewIdentity]
        #expect(allBoard.displayed == allIDs)
        #expect(allBoard.summary.unscheduled == 3)
        #expect(Set(allBoard.metrics.keys) == allIDs)

        let unassignedBoard = try project(.unassigned)
        #expect(unassignedBoard.displayed == [unassigned.reviewIdentity])

        let weekOneBoard = try project(.week(1))
        #expect(weekOneBoard.displayed == [weekOne.reviewIdentity])

        let weekTwoBoard = try project(.week(2))
        #expect(weekTwoBoard.displayed == [weekTwo.reviewIdentity])

        let calendarBoard = try project(.calendar)
        #expect(calendarBoard.displayed.isEmpty)

        let calendarUnscheduled = try project(.calendar, period: .init(focus: now, subset: .unscheduled))
        #expect(calendarUnscheduled.displayed == allIDs)
    }

    @Test("非法候选周无匹配，去重与全量在制位置保留")
    func invalidWeekDuplicateLinksAndLaneMembership() throws {
        let goal = UUID()
        let cycle = UUID()
        let weekOne = PlanItem(title: "第一周")
        let unassigned = PlanItem(title: "未定周")
        let outOfRange = PlanItem(title: "越界周")
        let items = [weekOne, unassigned, outOfRange]
        let invalidLow = GoalCyclePolicy.executionWeeksRange.lowerBound - 1
        let invalidHigh = GoalCyclePolicy.executionWeeksRange.upperBound + 1
        let links = [
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: weekOne.id,
                         reviewIdentity: weekOne.reviewIdentity, origin: .local, candidateWeekIndex: 1),
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: weekOne.id,
                         reviewIdentity: weekOne.reviewIdentity, origin: .local, candidateWeekIndex: 1),
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: unassigned.id,
                         reviewIdentity: unassigned.reviewIdentity, origin: .local, candidateWeekIndex: nil),
            GoalTaskLink(cycleID: cycle, goalID: goal, taskID: outOfRange.id,
                         reviewIdentity: outOfRange.reviewIdentity, origin: .local, candidateWeekIndex: invalidHigh)
        ]
        let now = Date.now
        let scope = try TaskBoardScope(items: items, catalog: nil, version: UUID(), enabled: false, now: now)
        let workScope = try PlanWorkScope().resolve(catalog: nil)

        for invalid in [invalidLow, -1, invalidHigh] {
            let filter = try TaskBoardProjection.GoalFilter(
                goalID: goal, links: links, items: items, scope: workScope,
                omniEnabled: false, mountedLibraries: [], weekScope: .week(invalid))
            let board = try TaskBoardProjection(scope: scope, state: .init(),
                                                period: .init(focus: now), goalFilter: filter)
            #expect(filter.instances.isEmpty)
            #expect(board.displayed.isEmpty)
        }

        let weekOneFilter = try TaskBoardProjection.GoalFilter(
            goalID: goal, links: links, items: items, scope: workScope,
            omniEnabled: false, mountedLibraries: [], weekScope: .week(1))
        let board = try TaskBoardProjection(scope: scope, state: .init(),
                                            period: .init(focus: now), goalFilter: weekOneFilter)
        let lane = try #require(board.lanes.first(where: { $0.id == .queue }))
        #expect(weekOneFilter.instances == [weekOne.reviewIdentity])
        #expect(lane.shown == [weekOne.reviewIdentity])
        #expect(Set(lane.all) == [weekOne.reviewIdentity, unassigned.reviewIdentity, outOfRange.reviewIdentity])
    }
}
