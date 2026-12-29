import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划中心的进行中显示")
struct PlanExecutionProjectionTests {
    private enum Example {
        static let monday = "2026-12-28", remote = "exampleClock", title = "阅读笔记"
        static let start = PlanClock(hour: 11, minute: .zero)
        static let minutes = 90, offset = TimeInterval(17)
        static let next = PlanClock(hour: 15, minute: .zero)
        static let reportStatus = "**" + PlanStatus.todo.label + "**"
    }

    @Test("远端任务到达精确开始时间后仅标记当前时段，周筛选、日报标记和报告保留未开始")
    func syncedStart() throws {
        let day = try WeekPolicy.decode(Example.monday)
        let start = try #require(Example.start.exactDate(on: day)).addingTimeInterval(Example.offset)
        let end = start.addingTimeInterval(TimeInterval(Example.minutes) * GanttSlotPlan.secondsPerMinute)
        let item = PlanItem(title: Example.title, origin: .omniFocus, planned: day, original: day,
                            remoteID: Example.remote, remotePlan: day)
        let plain = PlanItem(title: "仅日期", planned: day)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Example.remote], parents: [:], tags: [],
                                  plannedDates: [Example.remote: start], displayOnly: [],
                                  completionStates: [Example.remote: .init(repeating: false, past: false, modified: nil)],
                                  taskMeta: [Example.remote: .init(estimatedMinutes: Example.minutes, availability: .available)])
        let filter = PlanFilter(scope: .week, focus: day)
        func snapshot(_ now: Date, _ key: WeekPlanBreakdown) throws -> PlanCalendarSnapshot {
            let request = PlanRequest(version: UUID(), restricted: false, filter: filter, omniEnabled: true,
                                      projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(),
                                      zone: .current, today: day, timeline: false, backlog: .unscheduled, weekBreakdown: key)
            return try PlanCalendarSnapshot(request: request, items: [item, plain], preferences: .init(),
                libraries: [:], catalog: catalog, dependencies: [], calendar: .init(status: .off), now: now)
        }
        let before = try snapshot(day, .running)
        #expect(before.visibleRows.isEmpty && before.projection.nextExecutionChange == start)
        #expect(before.projection.executionPhases[item.id] == .upcoming)
        let active = try snapshot(start, .running)
        let page = active.projection
        #expect(active.visibleRows.isEmpty && page.rows.contains(item))
        #expect(page.nextExecutionChange == end && page.runningIDs.isEmpty)
        #expect(page.executionPhases[item.id] == .current && page.executionPhases[plain.id] == .unscheduled)
        #expect(page.stats.running == .zero && page.stats.waiting == page.rows.count)
        #expect(page.days.first?.stats == page.stats)
        let waiting = try snapshot(start, .waiting)
        #expect(Set(waiting.visibleRows.map(\.id)) == [plain.id, item.id])
        let mark = PlanCalendarMark(item: item, today: start, running: page.runningIDs.contains(item.id),
                                    phase: page.executionPhases[item.id])
        #expect(mark.displayedStatus == .todo && mark.stateLabel == PlanExecution.Phase.current.label)
        #expect(mark.item.plannedClock == nil && mark.item.actualMinutes == nil)
        let report = try PlanReport.make(page: page, filter: filter, group: .tag)
        #expect(report.body.contains(Example.reportStatus + PlanReport.Format.separator + Example.title))
        let material = try PlanReport.writingMaterial(page: page, filter: filter)
        #expect(material.contains(PlanStatus.todo.label + PlanReport.Format.separator + Example.title))
        let after = try snapshot(end, .running)
        #expect(after.visibleRows.isEmpty && after.projection.nextExecutionChange == nil)
        #expect(after.projection.executionPhases[item.id] == .missed)
    }

    @Test("本周重点改期后仍按实际排期刷新，不影响原周统计")
    func movedPin() throws {
        let monday = try WeekPolicy.decode(Example.monday)
        let filter = PlanFilter(scope: .week, focus: monday)
        let later = filter.interval.end
        let item = PlanItem(title: Example.title, planned: later, plannedClock: Example.start,
                            estimatedMinutes: Example.minutes)
        let start = try #require(Example.start.exactDate(on: later))
        let preferences = PlanPreferences(weeklyFocus: [WeekPolicy.key(monday): [item.id]])
        let request = PlanRequest(version: UUID(), restricted: false, filter: filter, omniEnabled: false,
                                  projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(),
                                  zone: .current, today: later, timeline: false, backlog: .unscheduled)
        func snapshot(_ now: Date) throws -> PlanCalendarSnapshot {
            try PlanCalendarSnapshot(request: request, items: [item], preferences: preferences, libraries: [:],
                                     catalog: nil, dependencies: [], calendar: .init(status: .off), now: now)
        }
        let before = try snapshot(later)
        #expect(before.nextExecutionChange == start && before.focusRunningIDs.isEmpty)
        let active = try snapshot(start)
        #expect(active.focusRunningIDs.isEmpty && active.focus == [item])
        #expect(active.projection.rows.isEmpty && active.projection.stats.running == .zero)
        let end = try #require(active.nextExecutionChange)
        let stopped = try snapshot(end)
        #expect(stopped.focusRunningIDs.isEmpty && stopped.nextExecutionChange == nil)
    }

    @Test("同一任务各段之间的空档不算进行中，复盘保持持久化状态")
    func multipleIntervals() throws {
        let day = try WeekPolicy.decode(Example.monday)
        let start = try #require(Example.start.exactDate(on: day))
        let next = try #require(Example.next.exactDate(on: day))
        var item = PlanItem(title: Example.title, original: day)
        try item.setScheduleParts([
            .init(day: day, clock: Example.start, minutes: Example.minutes),
            .init(day: day, clock: Example.next, minutes: Example.minutes)
        ])
        let finish = start.addingTimeInterval(TimeInterval(Example.minutes) * GanttSlotPlan.secondsPerMinute)
        func page(_ now: Date, _ scope: PlanScope) throws -> PlanProjection {
            try PlanProjection.make(items: [item], preferences: .init(), filter: .init(scope: scope, focus: day), now: now)
        }
        let gap = try page(finish, .week)
        #expect(gap.stats.waiting == 1 && gap.nextExecutionChange == next)
        #expect(gap.executionPhases[item.id] == .missed)
        let active = try page(next, .day)
        #expect(active.rows == [item] && active.stats.running == .zero)
        #expect(active.executionPhases[item.id] == .current)
        let review = try page(next, .review)
        #expect(review.executionPhases.isEmpty)
        #expect(review.stats.waiting == 1 && review.nextExecutionChange == nil)
        #expect(throws: Problem.self) { try page(Date(timeIntervalSinceReferenceDate: .nan), .day) }
    }
}
