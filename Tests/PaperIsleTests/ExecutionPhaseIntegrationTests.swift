import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("排期标记、执行证据与实际投入")
struct ExecutionPhaseIntegrationTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let task = "协议练习", summary = "完成请求示例", next = "核对响应"
        static let clock = PlanClock(hour: 10, minute: .zero)
        static let afternoon = PlanClock(hour: 15, minute: .zero)
        static let remote = "sampleGridTask"
        static let minutes = PlanClock.minutesPerHour
        static let second = TimeInterval(1)
        static let single = 1
    }

    @Test("日时间轴和周网格对同一天的分段分别标记，已执行任务保留整项状态")
    func gridReservations() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let first = PlanSchedulePart(day: day, clock: Sample.clock, minutes: Sample.minutes)
        let second = PlanSchedulePart(day: day, clock: Sample.afternoon, minutes: Sample.minutes)
        var item = PlanItem(title: Sample.task)
        try item.setScheduleParts([first, second])
        let layout = DayTimelineLayout.build(date: day, items: [item], catalog: nil)
        let a = try #require(layout.timedBlocks.first { $0.id == first.id })
        let b = try #require(layout.timedBlocks.first { $0.id == second.id })
        let gap = try first.interval().end
        let now = try second.interval().start
        let projected = PlanExecution(item, at: now, catalog: nil, settings: .init())
        #expect(projected.status == .todo && projected.phase == .current)
        #expect(a.reservationPhase(projected.phase, at: now) == .missed)
        #expect(b.reservationPhase(projected.phase, at: now) == .current)
        #expect(b.reservationPhase(.missed, at: gap) == .upcoming)
        #expect(a.reservationPhase(.doing, at: now) == .doing)
        #expect(b.reservationPhase(.done, at: now) == .done)
        #expect(a.reservationPhase(nil, at: now) == nil)
    }

    @Test("普通时间块保留排期投影的精确时刻判定，网格不按显示分钟提前开始")
    func gridClockPrecision() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let now = try #require(Sample.clock.exactDate(on: day))
        let start = now.addingTimeInterval(Sample.second)
        let item = PlanItem(title: Sample.task, origin: .omniFocus, planned: day, original: day,
                            remoteID: Sample.remote, remotePlan: day)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Sample.remote], parents: [:], tags: [],
                                  plannedDates: [Sample.remote: start], displayOnly: [],
                                  completionStates: [Sample.remote: .init(repeating: false, past: false, modified: nil)],
                                  taskMeta: [Sample.remote: .init(estimatedMinutes: Sample.minutes, availability: .available)])
        let layout = DayTimelineLayout.build(date: day, items: [item], catalog: catalog)
        let block = try #require(layout.timedBlocks.first)
        let before = PlanExecution(item, at: now, catalog: catalog, settings: .init())
        let active = PlanExecution(item, at: start, catalog: catalog, settings: .init())
        #expect(block.startClock == Sample.clock)
        #expect(block.reservationPhase(before.phase, at: now) == .upcoming)
        #expect(block.reservationPhase(active.phase, at: start) == .current)
    }

    @Test("跨天分段按本列日期显示，当前段不会让未来段提前开始")
    func days() throws {
        let first = try WeekPolicy.decode(Sample.monday)
        let second = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.single, to: first))
        let parts = [first, second].map { PlanSchedulePart(day: $0, clock: Sample.clock, minutes: Sample.minutes) }
        var item = PlanItem(title: Sample.task)
        try item.setScheduleParts(parts)
        let a = try #require(parts.first).interval(), b = try #require(parts.last).interval()
        func project(_ now: Date) throws -> PlanProjection {
            try PlanProjection.make(items: [item], preferences: .init(), filter: .init(scope: .week, focus: first), now: now)
        }
        let firstDay = try project(a.start)
        let active = try #require(firstDay.executionPhases[item.id])
        #expect(firstDay.rows == [item] && firstDay.stats.running == .zero)
        #expect(active == .current && firstDay.nextExecutionChange == a.end)
        #expect(active.onReservationDay(second, item: item, now: a.start) == .upcoming)
        let gap = try project(a.end)
        #expect(gap.executionPhases[item.id] == .missed && gap.nextExecutionChange == b.start)
        let secondDay = try project(b.start)
        let resumed = try #require(secondDay.executionPhases[item.id])
        #expect(resumed == .current && secondDay.nextExecutionChange == b.end)
        #expect(resumed.onReservationDay(first, item: item, now: b.start) == .missed)
        let mark = PlanCalendarMark(item: item, today: b.start, phase: resumed)
        #expect(mark.displayedStatus == .todo && mark.stateLabel == resumed.label)
        #expect(item.actualSeconds == .zero && item.status == .todo)
    }

    @Test("只记下一步保持待处理，记录本次完成后进入进行中，手动列优先且不增加用时")
    func evidenceAndPinnedLane() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let now = try #require(Sample.clock.exactDate(on: day))
        let item = PlanItem(title: Sample.task, planned: day, plannedClock: Sample.clock)
        func adding(_ item: PlanItem, summary: String) throws -> PlanItem {
            try PlanProgressRequest(item: item, version: UUID()).applying(
                summary: summary, next: Sample.next, session: nil, editing: nil, now: now)
        }
        func board(_ item: PlanItem, state: TaskBoardState = .init()) throws -> TaskBoardProjection {
            let scope = try TaskBoardScope(items: [item], catalog: nil, version: UUID(), enabled: false, now: now)
            return try TaskBoardProjection(scope: scope, state: state, period: .init(focus: day))
        }
        let planned = try adding(item, summary: "")
        let before = try board(planned)
        #expect(before.location[item.id] == .queue && before.summary.doing == .zero)
        let manual = try before.moving(item.id, to: .review, before: nil)
        let progressed = try adding(planned, summary: Sample.summary)
        let latest = try adding(progressed, summary: "")
        let after = try board(latest)
        #expect(after.location[item.id] == .doing && after.summary.doing == Sample.single)
        #expect(after.summary.actualSeconds == .zero && latest.actualSeconds == .zero)
        let pinned = try board(latest, state: manual)
        #expect(pinned.location[item.id] == .review && pinned.automaticTargets[item.id] == .doing)
        let restored = try pinned.restoringAutomatic(item.id)
        #expect(try board(latest, state: restored).location[item.id] == .doing)
        let page = try PlanProjection.make(items: [latest], preferences: .init(), filter: .init(scope: .day, focus: day), now: now)
        #expect(page.runningIDs == [item.id] && page.stats.running == Sample.single)
        #expect(page.rows == [latest] && latest.status == .todo)
    }

    @Test("系统时钟回拨到投入前，不提前计入进展或用时")
    func workCutoff() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let start = try #require(Sample.clock.exactDate(on: day))
        let finish = start.addingTimeInterval(Sample.second)
        var task = PlanItem(title: Sample.task, planned: day, plannedClock: Sample.clock)
        try task.recordWork(.init(kind: .manual, spans: [.init(start: start, end: finish)]))
        let atStart = PlanExecution(task, at: start, catalog: nil, settings: .init())
        #expect(atStart.status == .todo && atStart.phase == .current && atStart.nextChange == finish)
        let after = PlanExecution(task, at: finish, catalog: nil, settings: .init())
        #expect(after.status == .doing && after.phase == .doing)
    }

    @Test("核对结果中的未执行备注不会自动开始任务，补录部分用时后才计入执行")
    func reviewedReservation() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.single, to: day))
        let part = PlanSchedulePart(day: day, clock: Sample.clock, minutes: Sample.minutes)
        let later = PlanSchedulePart(day: next, clock: Sample.clock, minutes: Sample.minutes)
        var item = PlanItem(title: Sample.task, estimatedMinutes: part.minutes + later.minutes)
        try item.setScheduleParts([part, later])
        let interval = try part.interval()
        let review = try MissedPartReview(item: item, partID: part.id, day: day, version: UUID(), now: interval.end)
        let skipped = try review.applying(.skipped, now: interval.end)
        let upcoming = PlanExecution(skipped, at: interval.end, catalog: nil, settings: .init())
        #expect(upcoming.phase == .upcoming && skipped.actualSeconds == .zero)
        let span = PlanWorkSpan(start: interval.start, end: interval.start.addingTimeInterval(Sample.second))
        let partial = try review.applying(.partial(span), now: interval.end)
        let active = PlanExecution(partial, at: interval.end, catalog: nil, settings: .init())
        #expect(active.phase == .doing && partial.actualSeconds == Sample.single)
    }

    @Test("明确开始、完成和取消优先于时间，失联与无效时间不推断执行")
    func explicitAndUnavailable() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let start = try #require(Sample.clock.exactDate(on: day))
        var task = PlanItem(title: Sample.task, planned: day, plannedClock: Sample.clock)
        func projected(_ date: Date) -> PlanExecution {
            PlanExecution(task, at: date, catalog: nil, settings: .init())
        }
        #expect(projected(.distantPast).phase == .unscheduled)
        #expect(projected(.init(timeIntervalSinceReferenceDate: .nan)).nextChange == nil)
        task.missing = true
        #expect(projected(start).phase == .unscheduled)
        task.missing = false
        task.status = .doing
        #expect(projected(day).phase == .doing && task.actualSeconds == .zero)
        task.status = .done
        #expect(projected(start).phase == .done && projected(start).nextChange == nil)
        task.status = .cancelled
        #expect(projected(start).phase == .cancelled)
    }
}
