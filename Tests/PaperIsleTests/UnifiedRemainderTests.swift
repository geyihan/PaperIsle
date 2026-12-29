import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("补排输入与已预留时长")
struct UnifiedRemainderTests {
    private enum F {
        static let monday = "2026-12-28", title = "整理课程笔记"
        static let estimate = 120, logged = 40, reserved = 50, gap = 30, partial = 20
        static let clock = PlanCapacitySettings().workdayStart
        static let malformed = ["", " ", "0", "-1", "2.5", "３０", " 10", "31", "99999999999999999999"]
    }

    private let day: Date

    init() throws { day = try WeekPolicy.decode(F.monday) }

    private func split(estimate: Int? = F.estimate, reserved: Int = F.reserved) throws -> PlanItem {
        var item = PlanItem(title: F.title, estimatedMinutes: estimate, actualMinutes: F.logged)
        try item.setScheduleParts([.init(day: day, clock: F.clock, minutes: reserved, schedulePinned: true)])
        return item
    }

    private func input(_ item: PlanItem) -> SmartBatchInput {
        SmartBatchInput(source: .remainder, day: day, version: UUID(), omniEnabled: false, items: [item], now: day)
    }

    @Test("预计 120 分钟，实际 40 分钟，未来已排 50 分钟，本次可在 30 分钟内调整")
    func partialReservation() throws {
        let item = try split()
        let effort = try PlanRemainder(item: item, now: day)
        #expect(effort.estimateMinutes == F.estimate)
        #expect(effort.actualSeconds == F.logged * PlanWorkPolicy.secondsPerMinute)
        #expect(effort.remainingMinutes == F.estimate - F.logged)
        #expect(effort.futureMinutes == F.reserved && effort.gapMinutes == F.gap)
        #expect(SmartBatchPanelDraft.entryLimit(for: item, remainder: effort) == F.gap)
        let scope = input(item)
        var draft = SmartBatchPanelDraft(input: scope)
        #expect(try draft.request(for: scope).remaining[item.id] == F.reserved + F.gap)
        draft.reservations[item.id] = String(F.partial)
        let request = try draft.request(for: scope)
        #expect(request.remaining == [item.id: F.reserved + F.partial] && request.minutes.isEmpty)
        let total = try #require(request.remaining[item.id])
        #expect(try RemainingReservation(item: item, remaining: total, now: day).minutes == F.partial)
        draft.select(item.id, checked: false)
        #expect(draft.reservations.isEmpty && draft.durations.isEmpty)
        draft.select(item.id, checked: true)
        #expect(try draft.request(for: scope).remaining[item.id] == F.reserved + F.gap)
    }

    @Test("下周改期替换本周尚未开始的单段，输入上限和预填均按剩余工作量计算")
    func replacingSingleSlot() throws {
        let item = PlanItem(title: F.title, planned: day, plannedClock: F.clock,
                            estimatedMinutes: F.estimate, actualMinutes: F.logged)
        let next = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
        let scope = SmartBatchInput(source: .nextWeek, day: next, version: UUID(),
                                    omniEnabled: false, items: [item], now: day)
        let effort = try PlanRemainder(item: item, now: day)
        #expect(effort.gapMinutes == .zero && effort.futureMinutes == F.estimate)
        var draft = SmartBatchPanelDraft(input: scope)
        #expect(draft.selected.isEmpty)
        draft.select(item.id, checked: true)
        let limit = try #require(SmartBatchPanelDraft.entryLimit(for: item, remainder: effort))
        #expect(limit == F.estimate - F.logged)
        #expect(try draft.request(for: scope).minutes == [item.id: limit])
        draft.durations[item.id] = String(F.partial)
        #expect(try draft.request(for: scope).minutes == [item.id: F.partial])
        draft.durations[item.id] = String(F.estimate)
        #expect(throws: Problem.self) { try draft.request(for: scope) }
    }

    @Test("下周改期对已用尽估时的任务提前说明，避免勾选后无法填写分钟")
    func noWorkLeft() throws {
        let item = PlanItem(title: F.title, estimatedMinutes: F.estimate, actualMinutes: F.estimate)
        let next = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
        let scope = SmartBatchInput(source: .nextWeek, day: next, version: UUID(),
                                    omniEnabled: false, items: [item], now: day)
        #expect(scope.exclusion(item) == SmartBatchInput.Note.exhausted)
        #expect(SmartBatchPanelDraft(input: scope).selected.isEmpty)
    }

    @Test("本次分钟拒绝空值、非整数、超缺口、冲突字段和未选择任务")
    func rejectInvalidInput() throws {
        let item = try split()
        let scope = input(item)
        var draft = SmartBatchPanelDraft(input: scope)
        for invalid in F.malformed {
            draft.reservations[item.id] = invalid
            #expect(throws: Problem.self) { try draft.request(for: scope) }
        }
        draft.reservations[item.id] = String(F.partial)
        draft.durations[item.id] = String(F.reserved + F.partial)
        #expect(throws: Problem.self) { try draft.request(for: scope) }
        draft.durations.removeAll()
        draft.reservations[UUID()] = String(F.partial)
        #expect(throws: Problem.self) { try draft.request(for: scope) }
        let projection = try PlanRemainder(item: item, now: day)
        for invalid in [Int.min, Int.zero, Int.max, F.logged] {
            #expect(throws: Problem.self) { try projection.confirmedRemaining(forReservation: invalid) }
        }
    }

    @Test("未估时明确填写含未来的总量，已覆盖、当前时段及整项不能追加")
    func manualReview() throws {
        let item = try split(estimate: nil)
        let effort = try PlanRemainder(item: item, now: day)
        #expect(SmartBatchPanelDraft.entryLimit(for: item, remainder: effort) == nil)
        let scope = input(item)
        var draft = SmartBatchPanelDraft(input: scope)
        #expect(draft.selected.isEmpty)
        draft.select(item.id, checked: true)
        draft.reservations[item.id] = String(F.partial)
        #expect(throws: Problem.self) { try draft.request(for: scope) }
        draft.reservations.removeAll()
        draft.durations[item.id] = String(F.reserved)
        #expect(throws: Problem.self) { try draft.request(for: scope) }
        draft.durations[item.id] = String(F.reserved + F.partial)
        #expect(try draft.request(for: scope).remaining[item.id] == F.reserved + F.partial)
        let covered = try split(reserved: F.estimate - F.logged)
        let active = try PlanRemainder(item: split(), now: #require(F.clock.exactDate(on: day)))
        let single = PlanItem(title: F.title, estimatedMinutes: F.estimate)
        for effort in [try PlanRemainder(item: covered, now: day), active, try PlanRemainder(item: single, now: day)] {
            #expect(throws: Problem.self) { try effort.confirmedRemaining(forReservation: F.partial) }
        }
    }
}
