import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("分段任务的剩余时长补排")
struct RemainingReservationTests {
    private enum Fixture {
        static let monday = "2026-12-28"
        static let title = "整理课程笔记", other = "项目进展"
        static let hour = PlanClock.minutesPerHour, half = PlanCapacitySettings.defaultBlock
        static let morning = PlanCapacitySettings().workdayStart
        static let next = 1, two = 2, three = 3
        static let calendar = PlanPolicy.calendar
    }
    private typealias F = Fixture
    private let day: Date
    private let version = UUID()

    init() throws { day = try WeekPolicy.decode(F.monday) }

    private func offset(_ days: Int) throws -> Date {
        try #require(F.calendar.date(byAdding: .day, value: days, to: day))
    }

    private func time(_ hours: Int = .zero, on date: Date? = nil) throws -> Date {
        let clock = PlanClock(hour: F.morning.hour + hours, minute: .zero)
        return try #require(clock.exactDate(on: date ?? day))
    }

    private func task() throws -> PlanItem {
        var item = PlanItem(title: F.title, estimatedMinutes: F.hour * F.three)
        let prior = try offset(-F.next)
        let past = PlanSchedulePart(day: prior, clock: F.morning, minutes: F.hour, schedulePinned: true)
        let future = PlanSchedulePart(day: day, clock: F.morning, minutes: F.hour, schedulePinned: true)
        try item.setScheduleParts([past, future])
        // Actual effort straddles the week boundary. Its two dates must never
        // cause a second reservation or a second subtraction from remaining.
        let seconds = TimeInterval(F.half) * GanttSlotPlan.secondsPerMinute
        try item.recordWork(.init(kind: .manual, spans: [.init(start: day.addingTimeInterval(-seconds),
                                                               end: day.addingTimeInterval(seconds))]))
        return item
    }

    private func preview(_ request: SmartBatchRequest, _ items: [PlanItem], in home: URL,
                         now: Date? = nil, settings: PlanCapacitySettings = .init(),
                         dependencies: [PlanDependency] = [], busy: [CalendarBusySpan] = []) throws -> SmartBatchPlan {
        try SmartBatchPlan(request: request, now: now ?? time(-F.next), feed: .init(status: .ready, spans: busy),
                           enabled: true, readable: true, items: items, catalog: nil,
                           preferences: .init(capacitySettings: settings), dependencies: dependencies,
                           archive: .init(home: home))
    }

    private func temporary() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        return home
    }

    @Test("跨周投入和未来固定段分别核算，只补一次缺口，保留首段、用时和所有已有身份")
    func retainedReservations() throws {
        let home = try temporary()
        defer { try? FileManager.default.removeItem(at: home) }
        let item = try task()
        let other = PlanItem(title: F.other, planned: day, project: try .local(F.other),
                             plannedClock: .init(hour: F.morning.hour + F.two, minute: .zero), estimatedMinutes: F.hour)
        let request = SmartBatchRequest(day: day, version: version, selected: [item.id],
                                        remaining: [item.id: F.two * F.hour])
        let mirror = CalendarBusySpan(start: try time(), end: try time(F.next), isAllDay: false, displayOnly: true)
        let event = CalendarBusySpan(start: try time(F.next), end: try time(F.two), isAllDay: false)
        let busy = [mirror, event, event]
        let plan = try preview(request, [item, other], in: home, busy: busy)
        let fresh = try preview(request, [other, item], in: home, busy: busy)
        let updates = try plan.updates(refreshed: fresh, now: time(-F.next))
        let changed = try #require(updates.first)
        let row = try #require(plan.rows.first)
        #expect(row.minutes == F.hour && plan.count == F.next)
        #expect(try row.slots.first?.start == time(F.three))
        #expect(changed.actualSeconds == item.actualSeconds && changed.workLog == item.workLog)
        #expect(changed.estimatedMinutes == item.estimatedMinutes && changed.status == item.status)
        #expect(changed.scheduleParts?.first == item.scheduleParts?.first)
        #expect(changed.reviewIdentity == item.reviewIdentity && changed.scheduledPartMinutes == item.estimatedMinutes)
        let parts = try #require(changed.scheduleParts)
        let original = try #require(item.scheduleParts)
        #expect(original.allSatisfy { parts.contains($0) })
        let daySummary = try #require(plan.days.first)
        #expect(daySummary.after.scheduledCount == F.two && daySummary.after.meetingMinutes == F.hour)
        #expect(daySummary.after.scheduledMinutes - daySummary.before.scheduledMinutes == F.hour)
        let repeated = try preview(request, [changed, other], in: home, busy: busy)
        #expect(repeated.count == .zero && repeated.rows.first?.reason != nil)
        let revised = try preview(request, [item, other], in: home)
        #expect(throws: Problem.self) { try plan.updates(refreshed: revised, now: time(-F.next)) }
    }

    @Test("同日多段只用一个名额，按时长仍逐段扣减，拖放不能静默迁移或覆盖")
    func exactPlacement() throws {
        let home = try temporary()
        defer { try? FileManager.default.removeItem(at: home) }
        let item = try task()
        let target = try time(F.next)
        let count = PlanCapacitySettings(mode: .count, dailyCountLimit: F.next)
        let capped = PlanCapacitySettings(dailyWorkMinutes: F.hour)
        var request = SmartBatchRequest(day: day, version: version, selected: [item.id],
                                        remaining: [item.id: F.two * F.hour], placement: target)
        let plan = try preview(request, [item], in: home, settings: count)
        #expect(plan.rows.first?.slots.first?.start == target)
        #expect(plan.days.first?.after.scheduledCount == F.next)
        #expect(plan.days.first?.after.scheduledMinutes == F.two * F.hour)
        #expect(try preview(request, [item], in: home, settings: capped).count == .zero)
        let event = CalendarBusySpan(start: target, end: try time(F.two), isAllDay: false)
        #expect(try preview(request, [item], in: home, busy: [event]).count == .zero)
        request.placement = try time()
        #expect(try preview(request, [item], in: home, settings: count).count == .zero)
    }

    @Test("逐项使用前一项投影，已有未来段在窗口外也需扣除，既有首段不可更换")
    func projectedAndBounded() throws {
        let home = try temporary()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try task()
        var second = PlanItem(title: F.other, origin: .markdown, key: .init(library: UUID(), document: UUID()),
                              markdown: .init(line: F.next, text: F.other, heading: nil))
        let prior = PlanSchedulePart(day: try offset(-F.next), clock: F.morning, minutes: F.hour)
        let later = PlanSchedulePart(day: try offset(PlanPolicy.weekDays), clock: F.morning, minutes: F.hour)
        try second.setScheduleParts([prior, later])
        let stop = try offset(PlanPolicy.weekDays)
        let remaining = F.two * F.hour
        let request = SmartBatchRequest(day: day, version: version, selected: [first.id, second.id],
                                        endExclusive: stop, remaining: [first.id: remaining, second.id: remaining])
        let plan = try preview(request, [first, second], in: home)
        let fresh = try preview(request, [first, second], in: home)
        let starts = try [time(F.next), time(F.two)]
        #expect(plan.rows.compactMap { $0.slots.first?.start } == starts)
        #expect(plan.rows.allSatisfy { $0.minutes == F.hour })
        let changes = try plan.updates(refreshed: fresh, now: time(-F.next))
        let updated = try #require(changes.first { $0.id == second.id })
        #expect(updated.estimatedMinutes == nil && updated.key == second.key && updated.markdown == second.markdown)
        #expect(updated.scheduleParts?.last == later && updated.scheduleParts?.first == prior)
        try second.setScheduleParts([later])
        let confined = try preview(request, [first, second], in: home)
        #expect(confined.count == F.next && confined.rows.first { $0.id == second.id }?.reason != nil)
    }

    @Test("既有时段超估时、正在执行、依赖未完成或截止前排不下，全部保持原安排")
    func protectedWork() throws {
        let home = try temporary()
        defer { try? FileManager.default.removeItem(at: home) }
        var item = try task()
        var request = SmartBatchRequest(day: day, version: version, selected: [item.id],
                                        remaining: [item.id: F.hour * F.three])
        let overflow = try preview(request, [item], in: home)
        #expect(overflow.count == .zero && overflow.rows.first?.reason != nil)
        request.remaining[item.id] = F.two * F.hour
        #expect(try preview(request, [item], in: home, now: time()).count == .zero)
        let precursor = PlanItem(title: F.other)
        let edge = PlanDependency(predecessorID: precursor.id, successorID: item.id)
        let blocked = try preview(request, [precursor, item], in: home, dependencies: [edge])
        #expect(blocked.count == .zero && blocked.rows.first?.reason != nil)
        item.due = try time(F.next)
        #expect(try preview(request, [item], in: home).count == .zero)
    }

    @Test("只在限定周内补齐，允许分日而不截取排不下的部分")
    func boundedSplit() throws {
        let home = try temporary()
        defer { try? FileManager.default.removeItem(at: home) }
        var item = PlanItem(title: F.title, estimatedMinutes: F.three * F.hour)
        let prior = PlanSchedulePart(day: try offset(-F.next), clock: F.morning, minutes: F.hour)
        try item.setScheduleParts([prior])
        let settings = PlanCapacitySettings(dailyWorkMinutes: F.hour, workdayStart: F.morning,
                                           workdayEnd: .init(hour: F.morning.hour + F.next, minute: .zero))
        var request = SmartBatchRequest(day: day, version: version, selected: [item.id],
                                        endExclusive: try offset(F.next), remaining: [item.id: F.hour * F.two])
        let short = try preview(request, [item], in: home, settings: settings)
        #expect(short.count == .zero && short.rows.first?.slots.isEmpty == true)
        #expect(short.days.allSatisfy { $0.before == $0.after })
        request.endExclusive = try offset(F.two)
        let result = try preview(request, [item], in: home, settings: settings)
        let row = try #require(result.rows.first)
        #expect(row.minutes == F.two * F.hour && row.slots.count == F.two)
        #expect(result.days.allSatisfy { $0.after.scheduledMinutes == F.hour && $0.after.scheduledCount == F.next })
    }

    @Test("越界分钟、未选目标、重复输入和非法拖放在查询之前拒绝")
    func malformedRequests() throws {
        let item = try task()
        let now = try time(-F.next)
        for value in [Int.min, .zero, Int.max] {
            let request = SmartBatchRequest(day: day, version: version, selected: [item.id], remaining: [item.id: value])
            #expect(throws: Problem.self) { try request.range(now: now) }
        }
        var request = SmartBatchRequest(day: day, version: version, selected: [item.id],
                                        minutes: [item.id: F.hour], remaining: [item.id: F.hour])
        #expect(throws: Problem.self) { try request.range(now: now) }
        request.minutes = [:]
        request.remaining = [UUID(): F.hour]
        #expect(throws: Problem.self) { try request.range(now: now) }
        request.remaining = [item.id: F.hour]
        for date in [day, now.addingTimeInterval(TimeInterval(F.next)), .distantFuture, .distantPast] {
            request.placement = date
            #expect(throws: Problem.self) { try request.range(now: now) }
        }
        let multiple = SmartBatchRequest(day: day, version: version, selected: [item.id, UUID()],
                                         remaining: [item.id: F.hour], placement: try time())
        #expect(throws: Problem.self) { try multiple.range(now: now) }
    }

    @MainActor
    @Test("追加、重新读取和本机撤销维持已有段、记录与原估时")
    func commitUndo() throws {
        let home = try temporary()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.save(task(), replacing: nil)
        let item = try #require(store.items.first)
        let revision = UUID()
        let request = SmartBatchRequest(day: day, version: store.generation, selected: [item.id],
                                        remaining: [item.id: F.two * F.hour])
        let first = try preview(request, store.items, in: home)
        let fresh = try preview(request, store.items, in: home)
        let count = try store.commitSmartBatch(first, refreshed: fresh, calendarRevision: revision, now: time(-F.next))
        #expect(count == F.next)
        let saved = try #require(store.items.first)
        #expect(saved.workLog == item.workLog && saved.scheduleParts?.first == item.scheduleParts?.first)
        #expect(saved.scheduledPartMinutes == F.three * F.hour && saved.moves == item.moves)
        #expect(PlanStore(home: home).items == store.items)
        let undo = try #require(store.smartBatchUndo)
        try store.undoSmartBatch(undo, calendarRevision: revision)
        #expect(PlanStore(home: home).items == [item])
    }
}
