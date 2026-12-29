import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("当日智能收尾与只补缺口")
struct DayClosingDecisionTests {
    private enum F {
        static let monday = "2026-12-28", course = "课程练习", work = "复核文档"
        static let remote = "remote-item", external = "外部事项"
        static let morning = PlanCapacitySettings().workdayStart
        static let closing = PlanCapacitySettings().workdayEnd
        static let night = PlanClock(hour: 20, minute: .zero)
        static let budget = 120, recorded = 40, booked = 50, gap = 30
        static let half = 20, count = 2, minute = PlanWorkPolicy.secondsPerMinute
        static let short = 5
    }

    private let day: Date, next: Date, now: Date

    init() throws {
        let monday = try WeekPolicy.decode(F.monday)
        day = monday
        next = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: monday)?.end)
        now = try #require(F.closing.exactDate(on: monday))
    }

    private func split(future: Int = F.booked) throws -> PlanItem {
        var task = PlanItem(title: F.course, estimatedMinutes: F.budget)
        try task.setScheduleParts([
            .init(day: day, clock: F.morning, minutes: F.recorded),
            .init(day: next, clock: F.morning, minutes: future, schedulePinned: true)
        ])
        let delta = TimeInterval(F.half * F.minute)
        try task.recordWork(.init(kind: .manual, spans: [
            .init(start: day.addingTimeInterval(-delta), end: day.addingTimeInterval(delta))
        ]))
        return task
    }

    private func input(_ tasks: [PlanItem], version: UUID = UUID(), enabled: Bool = false) -> SmartBatchInput {
        SmartBatchInput(source: .evening, day: next, version: version, omniEnabled: enabled, items: tasks, now: now)
    }

    @Test("进展后补排仅填剩余总量，不得覆盖未来预留或手填超过剩余估时")
    func afterProgress() throws {
        let task = try split()
        let input = SmartBatchInput(source: .afterProgress, day: day, version: UUID(),
                                    omniEnabled: false, items: [task], now: now)
        var draft = SmartBatchPanelDraft(input: input)
        let request = try draft.request(for: input)
        #expect(request.remaining[task.id] == F.budget - F.recorded)
        #expect(request.remaining[task.id] == F.gap + F.booked)
        for invalid in [F.budget - F.half, F.booked] {
            draft.durations[task.id] = String(invalid)
            #expect(throws: Problem.self) { try draft.request(for: input) }
        }
    }

    private func decision(_ item: PlanItem) -> DayClosingDecision {
        .init(item: item, now: now, settings: .init(), catalog: nil)
    }

    @MainActor
    @Test("工作和学习混排，跨周只算当日实耗，保留固定分段且只补一次")
    func mixedBatch() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.save(split(), replacing: nil)
        try store.save(PlanItem(title: F.work, planned: day, estimatedMinutes: F.budget,
                                actualMinutes: F.recorded), replacing: nil)
        let initial = store.items
        let study = try #require(initial.first { $0.scheduleParts != nil })
        let job = try #require(initial.first { $0.scheduleParts == nil })
        let summary = try DayRoutineModel.eveningSummary(in: initial, today: day, catalog: nil,
            preferences: store.preferences, filter: .init(scope: .day, focus: day), now: now)
        #expect(summary.remainingToday.count == F.count && summary.movable == [job])
        #expect(summary.totalEffortSeconds == F.half * F.minute)
        #expect(decision(study) == .reserve(F.gap))
        let batch = input(summary.remainingToday, version: store.generation)
        let draft = SmartBatchPanelDraft(input: batch)
        let request = try draft.request(for: batch)
        #expect(request.minutes == [job.id: F.budget - F.recorded])
        #expect(request.remaining == [study.id: F.budget - F.recorded])
        func preview() throws -> SmartBatchPlan {
            try SmartBatchPlan(request: request, now: now, feed: .init(status: .off), enabled: false,
                readable: false, items: initial, catalog: nil, preferences: store.preferences, dependencies: [],
                archive: .init(home: home))
        }
        let first = try preview(), fresh = try preview(), revision = UUID()
        #expect(first.rows.first { $0.id == study.id }?.minutes == F.gap)
        #expect(first.rows.first { $0.id == job.id }?.minutes == F.budget - F.recorded)
        try batch.checkTime(for: request, at: now)
        let committed = try store.commitSmartBatch(first, refreshed: fresh, calendarRevision: revision, now: now)
        #expect(committed == F.count)
        let saved = try #require(store.items.first { $0.id == study.id })
        #expect(saved.scheduledPartMinutes == F.budget)
        #expect(saved.workLog == study.workLog && saved.actualSeconds == study.actualSeconds)
        #expect(saved.scheduleParts?.first == study.scheduleParts?.first)
        for part in study.scheduleParts ?? [] { #expect(saved.scheduleParts?.contains(part) == true) }
        #expect(SmartBatchPanelDraft(input: input(store.items)).selected.isEmpty)
        #expect(throws: Problem.self) {
            _ = try store.commitSmartBatch(first, refreshed: fresh, calendarRevision: revision, now: now)
        }
        let undo = try #require(store.smartBatchUndo)
        try store.undoSmartBatch(undo, calendarRevision: revision)
        #expect(PlanStore(home: home).items == initial)
    }

    @Test("未估时必须显式填写，已录投入不得重复排入，分段填写仍需总量")
    func requireDuration() throws {
        let unknown = PlanItem(title: F.course, planned: day)
        let note = PlanItem(title: F.work, origin: .markdown, planned: day,
            key: .init(library: UUID(), document: UUID()),
            markdown: .init(line: PlanArchivePolicy.firstPosition, text: F.work, heading: nil),
            estimatedMinutes: F.budget, actualMinutes: F.recorded)
        let study = try split()
        let batch = input([unknown, note, study])
        var draft = SmartBatchPanelDraft(input: batch)
        #expect(draft.selected == [note.id, study.id])
        #expect(decision(unknown) == .manual && batch.exclusion(unknown) == nil)
        draft.select(unknown.id, checked: true)
        #expect(throws: Problem.self) { try draft.request(for: batch) }
        draft.durations[unknown.id] = String(F.half)
        let request = try draft.request(for: batch)
        #expect(request.minutes == [unknown.id: F.half, note.id: F.budget - F.recorded])
        draft.durations[note.id] = String(F.budget)
        #expect(throws: Problem.self) { try draft.request(for: batch) }
        draft.durations[note.id] = nil
        for bad in [F.booked, F.half, F.budget] {
            draft.durations[study.id] = String(bad)
            #expect(throws: Problem.self) { try draft.request(for: batch) }
        }
    }

    @Test("排满、错过、进行中、整项固定、未来时段和已投入的外部任务不顺延")
    func preserved() throws {
        let covered = try split(future: F.budget - F.recorded)
        var missed = PlanItem(title: F.course, estimatedMinutes: F.budget)
        try missed.setScheduleParts([.init(day: day, clock: F.morning, minutes: F.budget)])
        let started = PlanItem(title: F.course, planned: day, plannedClock: F.closing, estimatedMinutes: F.gap)
        let later = PlanItem(title: F.course, planned: day, plannedClock: F.night, estimatedMinutes: F.gap)
        let held = PlanItem(title: F.work, planned: day, estimatedMinutes: F.gap, schedulePinned: true)
        let remote = PlanItem(title: F.external, origin: .omniFocus, planned: day, remoteID: F.remote,
                              estimatedMinutes: F.budget, actualMinutes: F.recorded)
        let exceeded = PlanItem(title: F.work, planned: day, estimatedMinutes: F.gap, actualMinutes: F.recorded)
        #expect(decision(covered) == .covered && decision(later) == .covered)
        #expect(decision(started) == .active && decision(held) == .pinned)
        #expect(decision(missed) == .review && decision(exceeded) == .review)
        #expect(decision(remote) == .external)
        let batch = input([covered, missed, started, later, held, remote, exceeded], enabled: true)
        #expect(SmartBatchPanelDraft(input: batch).selected.isEmpty)
        for item in batch.items {
            #expect(batch.exclusion(item) != nil)
            #expect(throws: Problem.self) { try SmartBatchPanelDraft(items: [item]).request(for: batch) }
        }
    }

    @Test("短任务保留本地精确时长，外部任务提示最小预留且不覆盖估时")
    func shortTasks() throws {
        let remote = PlanItem(title: F.external, origin: .omniFocus, planned: day, remoteID: F.remote,
                              estimatedMinutes: F.short)
        let local = PlanItem(title: F.work, planned: day, estimatedMinutes: F.short)
        #expect(decision(local) == .reserve(F.short))
        #expect(decision(remote) == .shortExternal(F.short))
        #expect(decision(remote).label.contains(PlanTimeModel.formatMinutes(DayTimelineLayout.minBlockMinutes)))
        let batch = input([remote, local], enabled: true)
        let request = try SmartBatchPanelDraft(input: batch).request(for: batch)
        #expect(request.selected == [remote.id, local.id])
        #expect(request.minutes == [local.id: F.short])
    }

    @Test("跨日及跨越同日即将开始的固定段时拒绝旧确认")
    func expired() throws {
        var task = try split()
        var parts = try #require(task.scheduleParts)
        parts[parts.startIndex].clock = F.night
        parts[parts.startIndex].minutes = F.half
        parts[parts.startIndex].schedulePinned = true
        try task.setScheduleParts(parts)
        let batch = input([task])
        let request = try SmartBatchPanelDraft(input: batch).request(for: batch)
        let boundary = try #require(F.night.exactDate(on: day))
        try batch.checkTime(for: request, at: now)
        #expect(throws: Problem.self) { try batch.checkTime(for: request, at: boundary) }
        #expect(throws: Problem.self) { try batch.checkTime(for: request, at: next) }
    }

    @MainActor
    @Test("关闭扩展后今日收尾和个人日报不引用离线副本")
    func offline() throws {
        let local = try split()
        let remote = PlanItem(title: F.external, origin: .omniFocus, planned: day, remoteID: F.remote)
        let tasks = try DayEveningSheet.personalItems([remote, local], catalog: nil)
        let summary = try DayRoutineModel.eveningSummary(in: tasks, today: day, catalog: nil,
            preferences: .init(), filter: .init(scope: .day, focus: day), now: now)
        #expect(summary.remainingToday == [local])
        #expect(summary.plan.total == tasks.count && summary.movable.isEmpty)
    }
}
