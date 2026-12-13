import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划中心下周排期")
struct WeekScheduleTests {
    private enum Sample {
        static let monday = DateComponents(year: 2026, month: 12, day: 28)
        static let next = DateComponents(year: 2027, month: 1, day: 4)
        static let reason = "等待联调"
        static let session = UUID()
    }

    private func day(_ offset: Int = 0) throws -> Date {
        let first = try #require(PlanPolicy.calendar.date(from: Sample.monday))
        return try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: first))
    }

    @Test func multiSelectionMovesAcrossYearAndOnlyCountsRemainingTasks() throws {
        let first = try day(), monday = try day(PlanPolicy.weekDays)
        let early = PlanItem(title: "本周", planned: first)
        let late = PlanItem(title: "外部临时", origin: .omniFocus, status: .doing,
                            planned: try day(6), extra: true, remoteID: "omni")
        let existing = PlanItem(title: "下周已有", planned: monday)
        let excluded = [
            PlanItem(title: "未排期", due: first),
            PlanItem(title: "更早", planned: try day(-1)),
            PlanItem(title: "更晚", planned: try day(14)),
            PlanItem(title: "取消", status: .cancelled, planned: first),
            PlanItem(title: "完成", status: .done, planned: monday, completed: monday),
            PlanItem(title: "失联", origin: .omniFocus, planned: monday, remoteID: "gone", missing: true)
        ]
        let scope = try WeekSchedule(items: excluded + [late, existing, early], start: first)
        #expect(scope.days.first == PlanPolicy.calendar.date(from: Sample.next))
        let sunday = try day(13)
        #expect(scope.days.count == PlanPolicy.weekDays && scope.days.last == sunday)
        var draft = WeekScheduleDraft()
        let page = try scope.preview(draft)
        #expect(page.waiting.map(\.id) == [early.id, late.id])
        #expect(page.byDay[monday]?.map(\.id) == [existing.id])
        #expect(!draft.dirty)
        draft.selected = page.selectable
        #expect(draft.dirty)
        draft = try scope.assigning(draft.selected, to: monday, draft: draft)
        let updated = try scope.preview(draft)
        #expect(updated.changed.count == 2 && updated.waiting.isEmpty && draft.selected.isEmpty)
        #expect(updated.byDay[monday]?.count == 3)
        for unavailable in excluded {
            #expect(throws: Problem.self) {
                try scope.validate(changes: [unavailable.id: monday], reason: Sample.reason)
            }
        }
    }

    @Test func draggingASelectionOrPendingRowReplacesItsTargetWithoutDuplicatingIt() throws {
        let first = try day(), monday = try day(7), tuesday = try day(8)
        let a = PlanItem(title: "排期", planned: first)
        let b = PlanItem(title: "核对", planned: first)
        let c = PlanItem(title: "复测", planned: monday)
        let scope = try WeekSchedule(items: [a, b, c], start: first)
        var draft = WeekScheduleDraft(selected: [a.id, b.id])
        func move(_ item: PlanItem, from: Date, to: Date) throws {
            let payload = WeekScheduleTransfer(session: Sample.session, task: item.id, from: from)
            draft = try scope.drop([payload], session: Sample.session, on: to, draft: draft)
        }
        try move(a, from: first, to: monday)
        #expect(draft.changes == [a.id: monday, b.id: monday])
        try move(a, from: monday, to: tuesday)
        try move(c, from: monday, to: tuesday)
        let page = try scope.preview(draft)
        #expect(page.byDay[monday]?.map(\.id) == [b.id])
        #expect(page.byDay[tuesday]?.count == 2 && page.changed.count == 3)
        try move(c, from: tuesday, to: monday)
        #expect(draft.changes[c.id] == nil)
        #expect(try scope.preview(draft).changed.count == 2)
    }

    @Test func forgedDuplicateAndStaleDropsAreRejectedBeforeAnyChange() throws {
        let first = try day(), target = try day(7)
        let a = PlanItem(title: "校验", planned: first)
        let scope = try WeekSchedule(items: [a], start: first)
        let valid = WeekScheduleTransfer(session: Sample.session, task: a.id, from: first)
        let invented = WeekScheduleTransfer(session: Sample.session, task: UUID(), from: first)
        let stale = WeekScheduleTransfer(session: Sample.session, task: a.id, from: target)
        let foreign = WeekScheduleTransfer(session: UUID(), task: a.id, from: first)
        let draft = WeekScheduleDraft()
        for values in [[], [valid, valid], [invented], [stale], [foreign]] {
            #expect(throws: Problem.self) {
                try scope.drop(values, session: Sample.session, on: target, draft: draft)
            }
        }
        #expect(throws: Problem.self) { try scope.assigning([a.id, UUID()], to: target, draft: draft) }
        #expect(!draft.dirty)
    }

    @Test func successfulCommitClearsTheDraftAndFailurePreservesEverything() throws {
        let first = try day(), target = try day(12)
        let a = PlanItem(title: "续排", planned: first)
        let other = PlanItem(title: "未分配", planned: first)
        let scope = try WeekSchedule(items: [a, other], start: first)
        var draft = WeekScheduleDraft(changes: [a.id: target], reason: "  " + Sample.reason + "  ")
        let before = draft
        #expect(throws: Problem.self) {
            try scope.apply(&draft) { _, _ in throw PlanArchivePolicy.stale }
        }
        #expect(draft == before)
        draft.selected = [other.id]
        var called = false
        #expect(throws: Problem.self) { try scope.apply(&draft) { _, _ in called = true } }
        #expect(!called)
        draft.selected = []
        try scope.apply(&draft) { changes, reason in
            #expect(changes == before.changes && reason == Sample.reason)
            called = true
        }
        #expect(called && !draft.dirty)
    }

    @Test func rejectedInputBlocksTheOldReasonButTransientFailureCanBeRetried() throws {
        let first = try day(), target = try day(7)
        let item = PlanItem(title: "重试", planned: first)
        let scope = try WeekSchedule(items: [item], start: first)
        var draft = WeekScheduleDraft(changes: [item.id: target], reason: Sample.reason)
        draft.editReason(Sample.reason + "\n")
        #expect(!draft.canApply && draft.reasonRejected)
        var committed = false
        #expect(throws: Problem.self) { try scope.apply(&draft) { _, _ in committed = true } }
        #expect(!committed)
        draft.editReason(Sample.reason)
        #expect(throws: Problem.self) { try scope.apply(&draft) { _, _ in throw PlanArchivePolicy.failed } }
        #expect(draft.canApply && draft.changes[item.id] == target)
        try scope.apply(&draft) { _, _ in committed = true }
        #expect(committed && !draft.dirty)
    }

    @Test func invalidStartsTargetsReasonsAndUnchangedDatesFail() throws {
        let first = try day(), target = try day(7)
        let a = PlanItem(title: "校验", planned: first)
        let existing = PlanItem(title: "下周", planned: target)
        for start in [try day(1), first.addingTimeInterval(1), Date.distantFuture, Date(timeIntervalSince1970: .nan)] {
            #expect(throws: Problem.self) { try WeekSchedule(items: [a], start: start) }
        }
        let scope = try WeekSchedule(items: [a, existing], start: first)
        for invalid in [first, try day(14), target.addingTimeInterval(1), Date(timeIntervalSince1970: .nan)] {
            #expect(throws: Problem.self) { try scope.validate(changes: [a.id: invalid], reason: Sample.reason) }
        }
        for invalid in ["", " ", "原因\n", "\t原因", String(repeating: "文", count: PlanPolicy.maxReason + 1)] {
            #expect(throws: Problem.self) { try scope.validate(changes: [a.id: target], reason: invalid) }
        }
        #expect(throws: Problem.self) { try scope.validate(changes: [:], reason: Sample.reason) }
        #expect(throws: Problem.self) { try scope.validate(changes: [existing.id: target], reason: Sample.reason) }
    }

    @Test func boundsAndLockedHistoryArePreserved() throws {
        let first = try day(), target = try day(7)
        let item = PlanItem(title: "上限", planned: first)
        #expect(throws: Problem.self) { try WeekSchedule(items: [item, item], start: first) }
        #expect(throws: Problem.self) {
            try WeekSchedule(items: Array(repeating: item, count: PlanPolicy.maxItems + 1), start: first)
        }
        var locked = item
        locked.original = first
        let prior = try day(-1)
        locked.moves = (0..<PlanPolicy.maxMoves).map { step in
            let even = step.isMultiple(of: 2)
            return PlanMove(from: even ? first : prior, to: even ? prior : first, reason: Sample.reason, at: first)
        }
        let scope = try WeekSchedule(items: [locked], start: first)
        let page = try scope.preview(WeekScheduleDraft())
        #expect(page.waiting.first?.locked == true && page.selectable.isEmpty)
        #expect(throws: Problem.self) { try scope.validate(changes: [locked.id: target], reason: Sample.reason) }
        let empty = try WeekSchedule(items: [], start: first)
        #expect(try empty.preview(WeekScheduleDraft()).waiting.isEmpty)
    }
}
