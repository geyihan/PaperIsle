import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("重复任务的高频操作边界")
struct LocalRepeatFlowTests {
    private enum Sample {
        static let day = "2027-01-04", following = 1, later = 2
        static let title = "午间练习", normal = "核对资料"
        static let clock = PlanClock(hour: 11, minute: 30)
        static let due = PlanClock(hour: 16, minute: 15)
    }

    private func repeating() throws -> PlanItem {
        let day = try WeekPolicy.decode(Sample.day)
        let tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.following, to: day))
        let due = try #require(Sample.due.exactDate(on: tomorrow))
        var task = PlanItem(title: Sample.title, planned: day, original: day,
                            due: due, plannedClock: Sample.clock)
        task.localRepeat = LocalRepeat(seriesID: task.id, frequency: .daily)
        return task
    }

    @Test("移回未排期时保留重复任务，移动到明天时仍允许整批移动")
    func mixedClosing() throws {
        let recurring = try repeating()
        let day = try #require(recurring.planned)
        let normal = PlanItem(title: Sample.normal, planned: day, original: day)
        let today = try DayRoutineModel.eveningSummary(in: [recurring, normal], today: day, catalog: nil,
                                                       preferences: .init(), filter: .init(), now: day)
        #expect(today.movable(to: nil) == [normal])
        let following = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.following, to: day))
        #expect(today.movable(to: following).count == today.remainingToday.count)
        let options = QuickRescheduleModel.choices(for: recurring, today: day)
        #expect(options.first { $0.option == .clear }?.disabled == true)
        #expect(options.first { $0.option == .tomorrow }?.disabled == false)
        #expect(!LocalTaskTree.canAddChild(to: recurring))
        var candidate = recurring
        #expect(throws: Problem.self) { try candidate.setScheduleParts([]) }
        #expect(candidate == recurring)
    }

    @Test("下一期保留时刻和截止日间距，历史期不允许在日历重开")
    func transitions() throws {
        let current = try repeating()
        let day = try #require(current.planned)
        let done = try PlanWorkflow.updating(current, status: .done, now: day)
        let successor = try #require(try LocalRepeatPolicy.successor(before: current, after: done))
        let following = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.following, to: day))
        let later = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.later, to: day))
        let due = try #require(Sample.due.exactDate(on: later))
        #expect(successor.planned == following)
        #expect(successor.plannedClock == Sample.clock)
        #expect(successor.due == due)
        #expect(!PlanCalendarMark(item: done, today: day).canToggle)
        #expect(PlanCalendarMark(item: successor, today: day).canToggle)
        let stopped = try PlanWorkflow.updating(current, status: .cancelled)
        #expect(throws: Problem.self) { try LocalRepeatPolicy.validateSeries([stopped, successor]) }
        var skipped = stopped
        skipped.localRepeat?.skipped = true
        try LocalRepeatPolicy.validateSeries([skipped, successor])
        #expect(PlanCalendarMark(item: skipped, today: day).stateLabel == LocalRepeatPolicy.skippedLabel)
        skipped.plannedClock = nil
        #expect(throws: Problem.self) { try LocalRepeatPolicy.successor(before: current, after: skipped) }
        skipped.plannedClock = current.plannedClock
        skipped.planned = successor.planned
        #expect(throws: Problem.self) { try LocalRepeatPolicy.successor(before: current, after: skipped) }
    }
}
