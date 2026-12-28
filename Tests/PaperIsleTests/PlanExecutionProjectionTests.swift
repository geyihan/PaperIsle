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
    }

    @Test("远端任务到达精确开始时间后，周筛选、日报标记和报告一致，原任务保持可写回")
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
        let active = try snapshot(start, .running)
        let page = active.projection
        #expect(active.visibleRows == [item] && active.visibleRows.first?.status == .todo)
        #expect(page.nextExecutionChange == end && page.runningIDs == [item.id])
        #expect(page.stats.running == 1 && page.stats.waiting == 1)
        #expect(page.days.first?.stats == page.stats)
        let waiting = try snapshot(start, .waiting)
        #expect(waiting.visibleRows == [plain])
        let mark = PlanCalendarMark(item: item, today: start, running: page.runningIDs.contains(item.id))
        #expect(mark.displayedStatus == .doing && mark.stateLabel == PlanStatus.doing.label)
        #expect(mark.item.plannedClock == nil && mark.item.actualMinutes == nil)
        let report = try PlanReport.make(page: page, filter: filter, group: .tag)
        #expect(report.body.contains("**进行中** · " + Example.title))
        let material = try PlanReport.writingMaterial(page: page, filter: filter)
        #expect(material.contains("进行中 · " + Example.title))
        let after = try snapshot(end, .running)
        #expect(after.visibleRows.isEmpty && after.projection.nextExecutionChange == nil)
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
        #expect(active.focusRunningIDs == [item.id] && active.focus == [item])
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
        let active = try page(next, .day)
        #expect(active.rows == [item] && active.stats.running == 1)
        let review = try page(next, .review)
        #expect(review.stats.waiting == 1 && review.nextExecutionChange == nil)
        #expect(throws: Problem.self) { try page(Date(timeIntervalSinceReferenceDate: .nan), .day) }
    }
}
