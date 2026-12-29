import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("从今日空档精确排入工作与学习任务")
struct TodaySlotPlanTests {
    private enum F {
        static let monday = "2026-12-28", study = "学习", work = "工作", remote = "remote"
        static let part = 30, gap = 40, total = 120, hour = PlanClock.minutesPerHour
        static let earlier = PlanClock(hour: 9, minute: .zero)
        static let target = PlanClock(hour: 11, minute: .zero)
        static let later = PlanClock(hour: 13, minute: .zero)
        static let now = PlanClock(hour: 10, minute: .zero)
        static let single = 1
        static let invalid = ["", "0", "45", "-1", "1.5", "二", "99999999"]
    }

    private let day: Date
    private let now: Date
    private let opening: DateInterval
    private let scope = TodaySlotPlan.Scope(version: UUID(), enabled: false, pending: false, filter: .init(), origin: nil)

    init() throws {
        let day = try WeekPolicy.decode(F.monday)
        self.day = day
        self.now = try #require(F.now.exactDate(on: day))
        let start = try #require(F.target.exactDate(on: day))
        self.opening = DateInterval(start: start, duration: TimeInterval(F.gap) * GanttSlotPlan.secondsPerMinute)
    }

    private func snapshot(_ items: [PlanItem], preferences: PlanPreferences = .init(),
                          catalog: OmniCatalog? = nil, feed: CalendarBusyFeed.Result = .init(status: .off),
                          dependencies: [PlanDependency] = []) -> TodaySlotPlan.Snapshot {
        .init(items: items, catalog: catalog, preferences: preferences, dependencies: dependencies,
              feed: feed, includeCalendar: feed.status != .off, readable: feed.status == .ready)
    }

    @Test("不用最早候选替代选中空档，保留总估时和累计投入，可缩短本次安排")
    func reserveShortPass() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let item = PlanItem(title: F.study, estimatedMinutes: F.total, actualMinutes: F.part)
        let snapshot = snapshot([item])
        let listing = try TodaySlotPlan(opening: opening, scope: scope, snapshot: snapshot, now: now)
        let candidate = try #require(listing.candidates.first)
        #expect(candidate.partial && candidate.minutes == F.gap)
        for value in F.invalid { #expect(candidate.duration(value) == nil) }
        let first = try listing.preview(candidate, minutes: F.part, snapshot: snapshot, now: now, archive: .init(home: home))
        let fresh = try listing.preview(candidate, minutes: F.part, snapshot: snapshot, now: now,
                                        archive: .init(home: home), previous: first)
        let changes = try first.updates(refreshed: fresh, now: now)
        let saved = try #require(changes.first)
        #expect(saved.plannedClock == F.target && saved.scheduledPartMinutes == F.part)
        #expect(saved.actualSeconds == item.actualSeconds && saved.estimatedMinutes == F.total)
        #expect(first.rows.first?.slots.first?.start == opening.start)
        #expect(try PlanRemainder(item: saved, now: now).gapMinutes == F.total - F.part - F.part)
    }

    @MainActor
    @Test("同日补一段只扣一次未来预留，固定段不动，提交防重并可撤销")
    func appendOnly() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        var item = PlanItem(title: F.study, estimatedMinutes: F.total, actualMinutes: F.part)
        try item.setScheduleParts([
            .init(day: day, clock: F.earlier, minutes: F.part),
            .init(day: day, clock: F.later, minutes: F.part, schedulePinned: true)
        ])
        try store.save(item, replacing: nil)
        let original = try #require(store.items.first)
        let input = snapshot(store.items)
        let scope = TodaySlotPlan.Scope(version: store.generation, enabled: false, pending: false, filter: .init(), origin: nil)
        let listing = try TodaySlotPlan(opening: opening, scope: scope, snapshot: input, now: now)
        let choice = try #require(listing.candidates.first)
        #expect(choice.minutes == F.gap && choice.future == F.part)
        let first = try listing.preview(choice, minutes: F.gap, snapshot: input, now: now, archive: .init(home: home))
        let fresh = try listing.preview(choice, minutes: F.gap, snapshot: input, now: now,
                                        archive: .init(home: home), previous: first)
        #expect(first.request.remaining[original.id] == F.gap + F.part)
        #expect(first.rows.first?.slots == [opening])
        let revision = UUID()
        let count = try store.commitSmartBatch(first, refreshed: fresh, calendarRevision: revision, now: now)
        #expect(count == F.single)
        let result = try #require(store.items.first)
        #expect(result.actualSeconds == original.actualSeconds && result.estimatedMinutes == F.total)
        #expect(result.scheduledPartMinutes == original.scheduledPartMinutes + F.gap)
        #expect(result.scheduleParts?.first == original.scheduleParts?.first)
        #expect(result.scheduleParts?.last == original.scheduleParts?.last)
        #expect(try PlanRemainder(item: result, now: now).gapMinutes == F.total - F.part - F.part - F.gap)
        #expect(throws: Problem.self) {
            _ = try store.commitSmartBatch(first, refreshed: fresh, calendarRevision: revision, now: now)
        }
        let undo = try #require(store.smartBatchUndo)
        try store.undoSmartBatch(undo, calendarRevision: revision)
        #expect(PlanStore(home: home).items == [original])
    }

    @Test("筛选外任务、容量上限、日历变化、开始后均不能抢占空档")
    func occupancy() throws {
        let item = PlanItem(title: F.study, estimatedMinutes: F.part)
        let other = PlanItem(title: F.work, planned: day, plannedClock: F.target, estimatedMinutes: F.gap)
        let hidden = TodaySlotPlan.Scope(version: UUID(), enabled: false, pending: false,
                                         filter: .init(query: F.study), origin: nil)
        let busy = CalendarBusySpan(start: opening.start, end: opening.end, isAllDay: false)
        let capacity = PlanPreferences(capacitySettings: .init(mode: .count, dailyCountLimit: F.single))
        let floating = PlanItem(title: F.work, planned: day)
        let full = snapshot([item, floating], preferences: capacity)
        #expect(try TodaySlotPlan(opening: opening, scope: hidden, snapshot: full, now: now).candidates.isEmpty)
        for source in [snapshot([item, other]),
                       snapshot([item], feed: .init(status: .partial)),
                       snapshot([item], feed: .init(status: .ready, spans: [busy]))] {
            #expect(throws: Problem.self) {
                try TodaySlotPlan(opening: opening, scope: hidden, snapshot: source, now: now)
            }
        }
        #expect(throws: Problem.self) {
            try TodaySlotPlan(opening: opening, scope: hidden, snapshot: snapshot([item]), now: opening.end)
        }
    }

    @Test("今日空档、补排、顺延、下周及进展后安排对本次分钟采用相同口径")
    func sharedReservationContract() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        var item = PlanItem(title: F.study, estimatedMinutes: F.total, actualMinutes: F.part)
        try item.setScheduleParts([
            .init(day: day, clock: F.earlier, minutes: F.part),
            .init(day: day, clock: F.later, minutes: F.part, schedulePinned: true)
        ])
        let source = snapshot([item])
        let listing = try TodaySlotPlan(opening: opening, scope: scope, snapshot: source, now: now)
        let candidate = try #require(listing.candidates.first)
        let effort = try PlanRemainder(item: item, now: now)
        #expect(candidate.remainder == effort && candidate.unreserved == effort.gapMinutes)
        let plan = try listing.preview(candidate, minutes: F.gap, snapshot: source, now: now, archive: .init(home: home))
        let next = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
        let entrances: [SmartBatchInput.Source] = [.evening, .remainder, .afterProgress, .nextWeek]
        for entrance in entrances {
            let input = SmartBatchInput(source: entrance, day: next, version: scope.version,
                                        omniEnabled: false, items: [item], now: now)
            var draft = SmartBatchPanelDraft(input: input)
            draft.reservations[item.id] = String(F.gap)
            let request = try draft.request(for: input)
            #expect(request.minutes.isEmpty && request.remaining == plan.request.remaining)
            let requestMinutes = try #require(request.remaining[item.id])
            let reservation = try RemainingReservation(item: item, remaining: requestMinutes, now: now)
            #expect(reservation.minutes == F.gap)
        }
    }

    @Test("整项改期可见原有定时预留，日期占位不充当未来工时")
    func existingReservationDisplay() throws {
        let item = PlanItem(title: F.study, planned: day, plannedClock: F.target,
                            estimatedMinutes: F.hour, actualMinutes: F.part)
        let future = try PlanRemainder(item: item, now: now, catalog: nil, settings: .init())
        #expect(future.futureMinutes == F.hour && future.gapMinutes == .zero)
        #expect(future.firstBoundary == opening.start && !future.active)
        let current = try PlanRemainder(item: item, now: opening.start, catalog: nil, settings: .init())
        #expect(current.active && current.futureMinutes == .zero)
        let past = try PlanRemainder(item: item, now: #require(current.firstBoundary),
                                     catalog: nil, settings: .init())
        #expect(!past.active && past.gapMinutes == F.hour - F.part)
        var floating = item
        floating.plannedClock = nil
        let display = try PlanRemainder(item: floating, now: now, catalog: nil, settings: .init())
        #expect(display == past)
    }

    @Test("按小时满载仍能把今天的日期任务定时，只有新任务消耗净余量")
    func replaceDateReservation() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let booked = PlanItem(title: F.study, planned: day, estimatedMinutes: F.hour)
        let fresh = PlanItem(title: F.work, estimatedMinutes: F.hour)
        let slot = DateInterval(start: opening.start, duration: TimeInterval(F.hour) * GanttSlotPlan.secondsPerMinute)
        for extra in [Int.zero, F.part] {
            let settings = PlanCapacitySettings(dailyWorkMinutes: F.hour + extra)
            let source = snapshot([booked, fresh], preferences: .init(capacitySettings: settings))
            let listing = try TodaySlotPlan(opening: slot, scope: scope, snapshot: source, now: now)
            let choice = try #require(listing.candidates.first { $0.item == booked })
            #expect(choice.minutes == F.hour)
            #expect((listing.candidates.first { $0.item == fresh }?.minutes ?? .zero) == extra)
            let plan = try listing.preview(choice, minutes: F.hour, snapshot: source, now: now, archive: .init(home: home))
            #expect(plan.rows.first?.slots == [slot])
        }
    }

    @Test("给日期任务定时不能释放另一项跨日任务分摊到今天的容量")
    func crossDayLoad() throws {
        let yesterday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -F.single, to: day))
        let ongoing = PlanItem(title: F.work, planned: yesterday, estimatedMinutes: F.total)
        let booked = PlanItem(title: F.study, planned: day, estimatedMinutes: F.total)
        let settings = PlanCapacitySettings(dailyWorkMinutes: F.hour)
        let source = snapshot([ongoing, booked], preferences: .init(capacitySettings: settings))
        let listing = try TodaySlotPlan(opening: opening, scope: scope, snapshot: source, now: now)
        #expect(listing.candidates.isEmpty)
    }

    @Test("按项满载时允许同一任务补段，保留已排时间且不新增任务名额")
    func reuseCountedTask() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        var item = PlanItem(title: F.study, estimatedMinutes: F.total, actualMinutes: F.part)
        try item.setScheduleParts([.init(day: day, clock: F.earlier, minutes: F.part)])
        let fresh = PlanItem(title: F.work, estimatedMinutes: F.part)
        let settings = PlanCapacitySettings(mode: .count, dailyCountLimit: F.single)
        let source = snapshot([item, fresh], preferences: .init(capacitySettings: settings))
        let listing = try TodaySlotPlan(opening: opening, scope: scope, snapshot: source, now: now)
        #expect(listing.candidates.map(\.item) == [item])
        let choice = try #require(listing.candidates.first)
        let plan = try listing.preview(choice, minutes: F.gap, snapshot: source, now: now, archive: .init(home: home))
        #expect(plan.rows.first?.slots == [opening])
    }

    @Test("过期、已固定、有后续安排、已投入满估时和前置任务未完成的任务不推荐")
    func blocked() throws {
        let done = PlanItem(title: F.study, estimatedMinutes: F.part, actualMinutes: F.part)
        let overdue = PlanItem(title: F.work, due: now)
        var pin = PlanItem(title: F.work, planned: day, plannedClock: F.later)
        pin.schedulePinned = true
        let booked = PlanItem(title: F.study, planned: day, plannedClock: F.earlier)
        let blocked = PlanItem(title: F.work)
        let edge = PlanDependency(predecessorID: done.id, successorID: blocked.id)
        let listing = try TodaySlotPlan(opening: opening, scope: scope,
            snapshot: snapshot([done, overdue, pin, booked, blocked], dependencies: [edge]), now: now)
        #expect(listing.candidates.isEmpty)
    }

    @Test("本日刚记录和无历史同序比较后，整项优先于只能分段的任务")
    func stableOrdering() {
        let item = PlanItem(title: F.study)
        let other = PlanItem(title: F.work)
        let a = TodaySlotPlan.Candidate(item: item, minutes: F.gap, unreserved: F.total,
                                        future: .zero, due: nil, priority: nil, idleDays: nil)
        let b = TodaySlotPlan.Candidate(item: other, minutes: F.part, unreserved: F.part,
                                        future: .zero, due: nil, priority: nil, idleDays: .zero)
        #expect(TodaySlotPlan.Candidate.earlier(b, a))
        #expect(!TodaySlotPlan.Candidate.earlier(a, b))
    }

    @Test("外部任务需完整放入当前空档，待刷新时只保留本地候选")
    func remote() throws {
        let id = F.remote
        let remote = PlanItem(title: F.work, origin: .omniFocus, remoteID: id)
        let local = PlanItem(title: F.study)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [id], parents: [:], tags: [],
            plannedDates: [:], displayOnly: [], completionStates: [id: .init(repeating: false, past: false, modified: nil)],
            taskMeta: [id: .init(estimatedMinutes: F.part)])
        let input = snapshot([remote, local], catalog: catalog)
        func choices(_ pending: Bool) throws -> [TodaySlotPlan.Candidate] {
            let scope = TodaySlotPlan.Scope(version: UUID(), enabled: true, pending: pending, filter: .init(), origin: nil)
            return try TodaySlotPlan(opening: opening, scope: scope, snapshot: input, now: now).candidates
        }
        let candidate = try #require(choices(false).first { $0.item == remote })
        #expect(candidate.minutes == F.part && !candidate.canShorten)
        #expect(try choices(true).map(\.item) == [local])
    }

    @Test("普通任务指定时刻必须是当日整分钟，拒绝多个目标及与分段落点混用")
    func exactStart() throws {
        var request = SmartBatchRequest(day: day, version: UUID(), selected: [UUID()], exactStart: opening.start)
        _ = try request.range(now: now)
        request.placement = opening.start
        #expect(throws: Problem.self) { try request.range(now: now) }
        request.placement = nil
        request.exactStart = opening.start.addingTimeInterval(TimeInterval(F.single))
        #expect(throws: Problem.self) { try request.range(now: now) }
        request.exactStart = opening.start
        request = SmartBatchRequest(day: day, version: UUID(), selected: [UUID(), UUID()], exactStart: opening.start)
        #expect(throws: Problem.self) { try request.range(now: now) }
    }
}
