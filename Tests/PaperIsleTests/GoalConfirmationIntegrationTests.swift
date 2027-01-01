import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("目标周确认与容量联动", .serialized)
struct GoalConfirmationIntegrationTests {
    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
        let calendar = GoalCycleCalendar.calendar(in: .current)
        return try #require(calendar.date(from: DateComponents(year: 2027, month: 1, day: day,
                                                               hour: hour, minute: minute)))
    }

    @Test("D02 仅当前日期相同不代表所选周的起止相同")
    func selectedWeekBoundaries() throws {
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let cycle = GoalCycle(title: "跨区", timeZoneID: shanghai.identifier, startWeekKey: "2027-01-04",
                              executionWeeks: 2)
        let next = try GoalCycleCalendar.windows(for: cycle)[1]
        #expect(GoalConfirmationStamp.matchesDeviceWeek(next, in: shanghai))
        #expect(!GoalConfirmationStamp.matchesDeviceWeek(next, in: losAngeles))
        let deviceMonday = try GoalCycleCalendar.mondayKey(containing: next.start, in: losAngeles)
        #expect(deviceMonday == "2027-01-04")
    }

    @Test("B02 D02 跨周和挂载变化禁止旧确认，第二分区失败后不重写第一分区")
    func guardedDualConfirmation() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let monday = try date(4, 9)
        var now = monday
        let plans = PlanStore(home: home, weekClock: { now }, weekCatalog: { false })
        let goals = GoalStore(home: home, clock: { now })
        let draft = try goals.createCycleDraft(title: "计划", startDate: now, executionWeeks: 12, timeZone: .current)
        let goal = try goals.addGoal(GoalItem(cycleID: draft.id, title: "交付", expectedOutcome: "写作",
            acceptanceCriteria: "核验", targetWeek: 12,
            primaryMetric: GoalMetric(name: "文章", kind: .count, unit: "篇", targetCount: 1)))
        let cycle = try goals.activateCycle(draft.id)
        let week = try GoalCycleCalendar.windows(for: cycle)[0]
        try plans.save(PlanItem(title: "整理", planned: monday, estimatedMinutes: 60), replacing: nil)
        let item = try #require(plans.items.first)
        _ = try goals.linkTask(item, toGoal: goal.id, isPrimary: true, candidateWeekIndex: week.index)
        let action = GoalCommitmentDraftItem(goalID: goal.id, taskID: item.id, reviewIdentity: item.reviewIdentity)

        func capture() throws -> GoalConfirmationStamp {
            try GoalConfirmationStamp.capture(cycle: cycle, window: week, planStore: plans, goalStore: goals,
                                              omniEnabled: false, mounted: [])
        }
        let preview = try plans.previewWeekConfirmation(focus: monday, omniEnabled: false)
        func submit(_ stamp: GoalConfirmationStamp, wholeWeek: Bool, mounted: Set<UUID> = []) throws -> GoalMultiStepReceipt {
            let tasks = try GoalStore.taskSnapshots(from: plans.items, preferences: plans.preferences, catalog: nil,
                omniEnabled: false, mountedLibraryIDs: mounted, weekWindow: week, now: now)
            return GoalDualConfirmationCoordinator.commitDual(confirmWholeWeek: wholeWeek, weekPreview: preview,
                confirmGoalCommitments: true, cycleID: cycle.id, weekIndex: week.index, drafts: [action],
                tasks: tasks, planStore: plans, goalStore: goals, omniEnabled: false,
                expectedGoalRevision: stamp.goalRevision, previewStamp: stamp, mounted: mounted)
        }
        let initial = try capture()
        let staleMount = try submit(initial, wholeWeek: true, mounted: [UUID()])
        #expect(staleMount.primaryArtifactStatus == .failedRetryable)
        #expect(staleMount.linkArtifactStatus == .failedRetryable)
        now = week.endExclusive
        let staleWeek = try submit(initial, wholeWeek: true)
        #expect(staleWeek.primaryArtifactStatus == .failedRetryable)
        #expect(staleWeek.linkArtifactStatus == .failedRetryable)
        #expect(goals.commitments.isEmpty)
        now = monday
        let fresh = try plans.previewWeekConfirmation(focus: monday, omniEnabled: false)
        #expect(fresh.confirmedAt == nil)
        goals.beforeCommitHook = { throw Problem("模拟目标归档写入中断") }
        let partial = try submit(capture(), wholeWeek: true)
        #expect(partial.primaryArtifactStatus == .succeeded)
        #expect(partial.linkArtifactStatus == .failedRetryable)
        #expect(goals.commitments.isEmpty)
        goals.beforeCommitHook = nil
        let retry = try submit(capture(), wholeWeek: false)
        #expect(retry.primaryArtifactStatus == .notSelected)
        #expect(retry.linkArtifactStatus == .succeeded)
        #expect(goals.commitments.count == 1)
        let final = try plans.previewWeekConfirmation(focus: monday, omniEnabled: false)
        #expect(final.confirmedAt == partial.weekPlanConfirmedAt && final.count == 1)
    }

    @Test("C02 日历只扣工作窗口内的重叠并集，失败或部分读取暂停推荐")
    func calendarReadAndOverlap() throws {
        let cycle = GoalCycle(title: "容量", timeZoneID: TimeZone.current.identifier,
                              startWeekKey: "2027-01-04", executionWeeks: 12)
        let week = try GoalCycleCalendar.windows(for: cycle)[0]
        let now = try date(4, 9)
        let spans = [
            CalendarBusySpan(start: try date(4, 8), end: try date(4, 10), isAllDay: false),
            CalendarBusySpan(start: try date(4, 9, 30), end: try date(4, 11), isAllDay: false)
        ]
        var settings = PlanCapacitySettings()
        settings.mode = .hours
        settings.dailyWorkMinutes = 360
        let office = PlanAvailabilityWindow(start: PlanClock(hour: 9, minute: 0), end: PlanClock(hour: 15, minute: 0))
        settings.availabilityWindows = [1: [], 2: [office], 3: [], 4: [], 5: [], 6: [], 7: []]
        func summary(_ status: CalendarBusyFeed.Status) throws -> GoalWeekCapacitySummary {
            try GoalCapacityEngine.evaluateWeek(weekWindow: week, goalActionTaskIDs: [], allItems: [],
                catalog: nil, dependencies: [], settings: settings,
                calendarState: GoalCalendarReadState(result: .init(status: status, spans: spans)), now: now)
        }
        let ready = try summary(.ready)
        let partial = try summary(.partial)
        let denied = try summary(.denied)
        let off = try summary(.off)
        #expect(ready.availableMinutes == 240 && !ready.slotRecommendationsPaused)
        #expect(ready.budgetDeficit(for: 300) == 60)
        #expect(ready.budgetDeficit(for: 180) == 0)
        #expect(ready.budgetDeficit(for: nil) == nil)
        #expect(ready.budgetDeficit(for: Int.max) == nil)
        #expect(partial.budgetDeficit(for: 300) == nil)
        #expect(denied.budgetDeficit(for: 300) == nil)
        #expect(partial.availableMinutes == 240 && partial.slotRecommendationsPaused)
        #expect(denied.availableMinutes == 360 && denied.slotRecommendationsPaused)
        #expect(off.availableMinutes == 360 && !off.slotRecommendationsPaused)
    }

    @Test("C03 已过期的排期不抵扣缺口，复用同一补排口径")
    func onlyFuturePartsCoverOpenWork() throws {
        let cycle = GoalCycle(title: "容量", timeZoneID: TimeZone.current.identifier,
                              startWeekKey: "2027-01-04", executionWeeks: 12)
        let week = try GoalCycleCalendar.windows(for: cycle)[0]
        let now = try date(5, 10)
        var item = PlanItem(title: "任务", estimatedMinutes: 120, actualMinutes: 20)
        item.workLog = PlanWorkLog(sessions: [
            PlanWorkSession(kind: .manual, spans: [PlanWorkSpan(start: try date(5, 9), end: try date(5, 9, 20))])
        ])
        let past = PlanSchedulePart(day: try date(4, 0), clock: PlanClock(hour: 11, minute: 0), minutes: 60)
        let future = PlanSchedulePart(day: try date(6, 0), clock: PlanClock(hour: 11, minute: 0), minutes: 60)
        try item.setScheduleParts([past, future])
        let demand = try GoalReservationDemand(item: item, week: week, now: now, catalog: nil, settings: .init())
        let capacity = try GoalCapacityEngine.evaluateWeek(weekWindow: week,
            goalActionTaskIDs: [(item.id, UUID())], allItems: [item], catalog: nil, dependencies: [],
            settings: .init(), calendarState: .disabled, now: now)
        let supplement = try GoalExecutionHelper.supplementPlan(for: item, now: now, catalog: nil, settings: .init())
        #expect(demand.gap == 40 && demand.scheduled == 60)
        #expect(capacity.uncoveredGoalActionMinutes == 40)
        #expect(supplement.gapToScheduleMinutes == 40)
    }
}
