import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("分段排期草稿")
struct PlanPartsEditorDraftTests {
    private enum Fixture {
        static let calendar = PlanPolicy.calendar
        static let day = calendar.startOfDay(for: ActionFixture.now)
        static let settings = PlanCapacitySettings()
        static let morning = settings.workdayStart
        static let evening = PlanClock(hour: 20, minute: 30)
        static let hour = PlanClock.minutesPerHour
        static let lesson = PlanItem(title: "课程练习", planned: day, plannedClock: morning,
                                     estimatedMinutes: hour + 1, actualMinutes: settings.defaultBlockMinutes)
    }
    private typealias F = Fixture

    private func draft(_ task: PlanItem = F.lesson,
                       settings: PlanCapacitySettings = F.settings) throws -> PlanPartsEditorDraft {
        try PlanPartsEditorDraft(task, version: UUID(), settings: settings, now: F.day)
    }

    @Test func splitRetainsExistingTimeAndNeverTurnsTheRemainderIntoLoggedTime() throws {
        var editing = try draft()
        let first = try #require(editing.rows.first)
        #expect(!editing.dirty)
        #expect(!editing.canAdd)
        try editing.split(first.id)
        #expect(editing.dirty)
        #expect(!editing.needsReason)
        let parts = try editing.checkedParts()
        let left = try #require(parts.first)
        let right = try #require(parts.last)
        #expect(parts.count == 2)
        #expect(left.id == first.id && right.id != first.id)
        #expect(left.minutes == right.minutes + 1)
        #expect(try left.interval().end == right.interval().start)
        var saved = F.lesson
        try saved.setScheduleParts(parts)
        #expect(saved.scheduledPartMinutes == F.lesson.estimatedMinutes)
        #expect(saved.actualMinutes == F.lesson.actualMinutes)
        #expect(saved.remainingPartMinutes == 0)
        #expect(editing.original == F.lesson)
        #expect(editing.original.scheduleParts == nil)
    }

    @Test func newRowsUseConfiguredWindowsAndRespectRemainingEstimate() throws {
        let short = PlanClock(hour: F.morning.hour, minute: 15)
        let later = PlanClock(hour: 21, minute: .zero)
        let weekday = F.calendar.component(.weekday, from: F.day)
        var settings = F.settings
        settings.availabilityWindows = [weekday: [.init(start: F.evening, end: later),
                                                 .init(start: F.morning, end: short)]]
        let task = PlanItem(title: "练习", estimatedMinutes: 40)
        var editing = try draft(task, settings: settings)
        #expect(editing.minutes == 15)
        try editing.add()
        let parts = try editing.checkedParts()
        #expect(parts.map(\.clock) == [F.morning, F.evening])
        #expect(parts.map(\.minutes) == [15, 25])
        #expect(!editing.outsideWindow)
        #expect(!editing.canAdd)
        #expect(throws: Problem.self) { try editing.add() }
        #expect(editing.minutes == task.estimatedMinutes)
    }

    @Test func calendarDayChangeNeedsReasonEvenIfRowsAreOutOfOrder() throws {
        var editing = try draft()
        let tomorrow = try #require(F.calendar.dateInterval(of: .day, for: F.day)?.end)
        let first = try #require(editing.rows.first)
        try editing.split(first.id)
        editing.rows[0].day = tomorrow
        #expect(!editing.needsReason)
        let reordered = try editing.checkedParts()
        #expect(reordered.first?.id != first.id)
        #expect(reordered.last?.id == first.id)
        editing.rows[1].day = tomorrow
        #expect(editing.needsReason)
        for rejected in ["", "  ", "改\n期", String(repeating: "期", count: PlanPolicy.maxReason + 1)] {
            editing.reason = rejected
            #expect(throws: Problem.self) { try editing.checkedParts() }
        }
        editing.reason = "明天继续练习"
        #expect(try editing.checkedParts().first?.day == tomorrow)
    }

    @Test func removingTheOnlyProvisionalRowCannotClearAnOrdinarySchedule() throws {
        var editing = try draft()
        var scheduled = F.lesson
        try scheduled.setScheduleParts(editing.checkedParts())
        editing.rows.removeAll()
        #expect(!editing.changed)
        #expect(throws: Problem.self) { try editing.checkedParts() }
        editing = try draft(scheduled)
        #expect(!editing.changed)
        editing.rows.removeAll()
        #expect(editing.changed && editing.needsReason)
        #expect(throws: Problem.self) { try editing.checkedParts() }
        editing.reason = "暂不安排"
        #expect(try editing.checkedParts().isEmpty)
    }

    @Test func invalidDurationCannotCommitThePreviousValue() throws {
        var editing = try draft()
        for text in ["", "-1", "+1", "2.5", " 10", "0", "1m", "１２",
                     String(PlanClock.minutesPerDay + 1), String(Int.max)] {
            editing.rows[0].duration = text
            #expect(editing.minutes == nil)
            #expect(!editing.canAdd)
            #expect(throws: Problem.self) { try editing.checkedParts() }
        }
        editing.rows[0].duration = String(F.hour)
        #expect(try editing.checkedParts().first?.minutes == F.hour)
        #expect(editing.original == F.lesson)
    }

    @Test func midnightStartsAnotherDayWithoutInventingAnEstimate() throws {
        let task = PlanItem(title: "阅读", planned: F.day, plannedClock: PlanClock(hour: 23, minute: 50))
        var editing = try draft(task)
        #expect(editing.minutes == 10)
        #expect(editing.outsideWindow)
        try editing.add()
        let parts = try editing.checkedParts()
        let tomorrow = try #require(F.calendar.dateInterval(of: .day, for: F.day)?.end)
        #expect(parts.first?.endLabel == "24:00")
        #expect(parts.last?.day == tomorrow)
        #expect(parts.last?.clock == F.morning)
        #expect(editing.original.estimatedMinutes == nil)
        editing.rows[0].duration = String(F.hour)
        #expect(throws: Problem.self) { try editing.checkedParts() }
    }

    @Test func incompatibleTasksStayOutOfTheEditor() {
        let blocked = [
            PlanItem(title: "外部", origin: .omniFocus),
            PlanItem(title: "完成", status: .done, completed: F.day),
            PlanItem(title: "取消", status: .cancelled),
            PlanItem(title: "节点", milestone: true),
            PlanItem(title: "跨日", durationDays: 2)
        ]
        for task in blocked {
            #expect(!PlanPartsEditorDraft.allows(task, settings: F.settings))
        }
        #expect(PlanPartsEditorDraft.allows(PlanItem(title: "本机"), settings: F.settings))
        #expect(PlanPartsEditorDraft.allows(PlanItem(title: "原文", origin: .markdown), settings: F.settings))
    }
}
