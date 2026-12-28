import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("单段改期冲突明细")
struct SegmentRescheduleConflictTests {
    private enum Fixture {
        static let day = PlanPolicy.calendar.startOfDay(for: ActionFixture.now)
        static let hour = PlanClock.minutesPerHour
        static let half = hour / 2, quarter = hour / 4
        static let first = PlanSchedulePart(day: day, clock: .init(hour: 9, minute: .zero), minutes: hour)
        static let last = PlanSchedulePart(day: day, clock: .init(hour: 11, minute: .zero), minutes: hour)
        static let busyStart = PlanClock(hour: last.clock.hour, minute: quarter)
        static let busyEnd = PlanClock(hour: last.clock.hour, minute: quarter + half)
        static let privateTitle = "不应出现在冲突明细中的标题"
        static let parts = [first, last]

        static func original() throws -> PlanItem {
            var item = PlanItem(title: "练习", estimatedMinutes: hour * parts.count)
            try item.setScheduleParts(parts)
            return item
        }
    }
    private typealias F = Fixture

    private func check(_ target: UUID?, others: [PlanItem] = [], busy: [CalendarBusySpan] = [],
                       parts: [PlanSchedulePart] = F.parts, expectRead: Bool = true) throws -> PlanPartsEditorConflicts {
        let original = try F.original()
        let expectedRange = try F.last.interval()
        return try PlanPartsEditorConflicts.check(original: original, parts: parts, version: UUID(),
            items: [original] + others, preferences: .init(), catalog: nil, dependencies: [],
            omniEnabled: false, calendarEnabled: true, only: target) { range in
                #expect(expectRead)
                if let target {
                    #expect(target == F.last.id)
                    #expect(range == expectedRange)
                }
                return .init(status: .ready, spans: busy)
            }
    }

    @Test func singleMoveIgnoresAnotherRowsOldCollision() throws {
        let other = PlanItem(title: F.privateTitle, planned: F.day, plannedClock: F.first.clock,
                             estimatedMinutes: F.hour)
        let all = try check(nil, others: [other])
        #expect(all.tasks == 1)
        #expect(all.detail(for: F.first.id) != nil)
        #expect(all.detail(for: F.last.id) == nil)
        let selected = try check(F.last.id, others: [other])
        #expect(selected.tasks == .zero)
        #expect(selected.warning == nil)
        #expect(selected.detail(for: F.first.id) == nil)
    }

    @Test func targetIsIdentifiedByIDAndDetailsDoNotRevealTaskTitles() throws {
        let other = PlanItem(title: F.privateTitle, planned: F.day, plannedClock: F.busyStart,
                             estimatedMinutes: F.half)
        let result = try check(F.last.id, others: [other], parts: [F.last, F.first])
        #expect(result.tasks == 1)
        let detail = try #require(result.detail(for: F.last.id))
        #expect(detail.contains(F.busyStart.label) && detail.contains(F.busyEnd.label))
        #expect(!detail.contains(F.privateTitle))
        #expect(result.detail(for: F.first.id) == nil)
    }

    @Test func overlappingCalendarCopiesCountOnlyTheirUnion() throws {
        let start = try #require(F.busyStart.exactDate(on: F.day))
        let end = try #require(F.busyEnd.exactDate(on: F.day))
        let event = CalendarBusySpan(start: start, end: end, isAllDay: false, title: F.privateTitle)
        let nested = CalendarBusySpan(start: start, end: start.addingTimeInterval(
            TimeInterval(F.quarter) * GanttSlotPlan.secondsPerMinute), isAllDay: false)
        let single = try check(F.last.id, busy: [event])
        let copies = try check(F.last.id, busy: [nested, event, event])
        let detail = try #require(copies.detail(for: F.last.id))
        #expect(single.detail(for: F.last.id) == detail)
        #expect(detail.contains(F.busyStart.label) && detail.contains(F.busyEnd.label))
        #expect(detail.contains("\(F.half) 分钟"))
        #expect(!detail.contains(F.privateTitle))
        #expect(copies.calendar && !copies.incomplete && copies.tasks == .zero)
    }

    @Test func calendarAndTaskOverlapIsNotChargedTwiceAndChangedSpanInvalidatesOverride() throws {
        let slot = try F.last.interval()
        let middle = try #require(PlanClock(hour: F.last.clock.hour, minute: F.half).exactDate(on: F.day))
        let event = CalendarBusySpan(start: slot.start, end: middle, isAllDay: false)
        let shifted = CalendarBusySpan(start: middle, end: slot.end, isAllDay: false)
        let task = PlanItem(title: F.privateTitle, planned: F.day, plannedClock: F.last.clock,
                            estimatedMinutes: F.half)
        let same = try check(F.last.id, others: [task], busy: [event])
        let later = try check(F.last.id, others: [task], busy: [shifted])
        let sameDetail = try #require(same.detail(for: F.last.id))
        let laterDetail = try #require(later.detail(for: F.last.id))
        #expect(same.tasks == later.tasks && same.calendar && later.calendar)
        #expect(sameDetail.contains("\(F.half) 分钟"))
        #expect(laterDetail.contains("\(F.hour) 分钟"))
        #expect(same != later)
    }

    @Test func adjacentTasksLeaveBothBoundariesFree() throws {
        let before = PlanClock(hour: F.last.clock.hour - 1, minute: .zero)
        let after = PlanClock(hour: F.last.clock.hour + 1, minute: .zero)
        let neighbors = [before, after].map {
            PlanItem(title: F.privateTitle, planned: F.day, plannedClock: $0, estimatedMinutes: F.hour)
        }
        let result = try check(F.last.id, others: neighbors)
        #expect(result.tasks == .zero && result.warning == nil)
        #expect(result.detail(for: F.last.id) == nil)
    }

    @Test func missingTargetAndInvalidSiblingFailBeforeCalendarRead() throws {
        #expect(throws: Problem.self) { try check(UUID(), expectRead: false) }
        var invalid = F.first
        invalid.clock = F.last.clock
        #expect(throws: Problem.self) { try check(F.last.id, parts: [invalid, F.last], expectRead: false) }
    }

    @Test func pinSurvivesManualEditingAndSplitting() throws {
        var original = try F.original()
        var pinned = F.last
        pinned.schedulePinned = true
        try original.setScheduleParts([F.first, pinned])
        var draft = try PlanPartsEditorDraft(original, version: UUID(), settings: .init(), now: F.day)
        let index = try #require(draft.rows.firstIndex { $0.id == pinned.id })
        draft.rows[index].clock = F.busyStart
        let edited = try draft.checkedParts()
        #expect(edited.last?.schedulePinned == true)
        try draft.split(pinned.id)
        let parts = try draft.checkedParts()
        #expect(parts.first == F.first)
        #expect(parts.dropFirst().first?.id == pinned.id)
        #expect(parts.dropFirst().allSatisfy { $0.schedulePinned == true })
        #expect(parts.map(\.minutes).reduce(.zero, +) == original.scheduledPartMinutes)
    }
}
