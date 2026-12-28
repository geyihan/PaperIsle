import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("Apple 日历排期回流")
struct CalendarTaskMoveTests {
    private enum Sample {
        static let id = "draft", history = "draft.0", title = "校对样稿"
        static let morning = PlanClock(hour: 9, minute: 30)
        static let afternoon = PlanClock(hour: 14, minute: 15)
        static let short = 8, regular = 30, longer = 75, recorded = 18
        static let beforeMidnight = PlanClock(hour: PlanClock.maxHour, minute: PlanClock.minutesPerHour - regular)
        static let day = "2026-12-14"
        static let pacific = "America/Los_Angeles"
        static let repeatedHour = DateComponents(year: 2026, month: 11, day: 1, hour: 1, minute: 30)
        static let beforeGap = DateComponents(year: 2026, month: 3, day: 8, hour: 1, minute: 30)
        static let second: TimeInterval = 1

        static func snapshot(planned: Date, past: Date? = nil, deferred: Date? = nil) -> OmniSnapshot {
            let ids = past == nil ? [id] : [id, history]
            var dates = [String: Date](), states = [String: OmniCatalog.CompletionState]()
            var metadata = [String: OmniCatalog.TaskMeta]()
            let records = ids.map { key -> OmniPlanRecord in
                let finished = key == history
                dates[key] = finished ? past : planned
                states[key] = .init(repeating: true, past: finished, modified: nil)
                metadata[key] = .init(estimatedMinutes: regular, deferDate: deferred)
                return OmniPlanRecord(id: key, title: title, project: nil, tags: [], planned: dates[key], due: nil,
                                      completed: finished ? past : nil, status: finished ? .completed : .open)
            }
            return OmniSnapshot(items: records, catalog: OmniCatalog(
                folders: [], projects: [], taskIDs: ids, parents: [:], tags: [], plannedDates: dates,
                displayOnly: [], completionStates: states, taskMeta: metadata))
        }
    }

    private typealias S = Sample
    private let first: Date, second: Date

    init() throws {
        first = try WeekPolicy.decode(S.day)
        second = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: first))
    }

    private func isolated(_ test: (PlanStore, URL) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try test(PlanStore(home: home), home)
    }

    private func block(_ day: Date, _ clock: PlanClock, _ minutes: Int = S.regular) throws -> DateInterval {
        let start = try #require(clock.exactDate(on: day))
        return DateInterval(start: start, duration: TimeInterval(minutes) * GanttSlotPlan.secondsPerMinute)
    }

    @Test("同日只调时刻，跨日仅记一次，不把计划时长加进实际工时")
    func local() throws {
        try isolated { store, home in
            let destination = try block(second, S.morning, S.longer)
            let due = try block(second, S.afternoon).start
            try store.save(PlanItem(title: S.title, status: .doing, planned: first, due: due,
                                    plannedClock: S.morning, actualMinutes: S.recorded), replacing: nil)
            let original = try #require(store.items.first)
            let sameDay = try block(first, S.afternoon, store.preferences.effectiveCapacity.defaultBlockMinutes)
            try store.applyCalendarMove(original, interval: sameDay, version: store.generation)
            let moved = try #require(store.items.first)
            #expect(moved.moves.isEmpty && moved.estimatedMinutes == nil && moved.plannedClock == S.afternoon)
            try store.applyCalendarMove(moved, interval: destination, version: store.generation)
            let current = try #require(store.items.first)
            #expect(current.due == due && current.original == first && current.planned == second)
            #expect(current.status == .doing && current.plannedClock == S.morning && current.actualMinutes == S.recorded)
            #expect(current.estimatedMinutes == S.longer && current.moves.count == 1)
            #expect(current.moves.first?.from == first && current.moves.first?.to == second)
            #expect(current.moves.first?.reason == CalendarTaskMove.reason)
            let revision = store.generation
            try store.applyCalendarMove(current, interval: destination, version: revision)
            #expect(revision == store.generation)
            #expect(PlanStore(home: home).items == [current])
        }
    }

    @Test("日历只改首段，保留其余时段、总估时、实际记录，同一改期重复到达不重复写入")
    func firstPartOnly() throws {
        try isolated { store, home in
            try store.save(PlanItem(title: S.title, status: .doing, planned: first, due: second,
                                    plannedClock: S.morning, estimatedMinutes: S.longer,
                                    actualMinutes: S.recorded), replacing: nil)
            let original = try #require(store.items.first)
            let start = PlanSchedulePart(day: first, clock: S.morning, minutes: S.regular)
            let end = PlanSchedulePart(day: second, clock: S.afternoon, minutes: S.regular)
            let parts = try store.saveScheduleParts([start, end], for: original, version: store.generation,
                                                    reason: CalendarTaskMove.reason)
            let version = store.generation
            for invalid in [try block(second, S.afternoon), try block(first, S.afternoon, S.longer)] {
                #expect(throws: Problem.self) { try store.applyCalendarMove(parts, interval: invalid, version: version) }
                #expect(store.generation == version && store.items == [parts])
            }
            let destination = try block(second, S.morning, S.short)
            try store.applyCalendarMove(parts, interval: destination, version: version)
            let moved = try #require(store.items.first)
            let expected = PlanSchedulePart(id: start.id, day: second, clock: S.morning, minutes: S.short)
            #expect(moved.scheduleParts == [expected, end])
            #expect(moved.planned == second && moved.estimatedMinutes == S.longer)
            #expect(moved.actualMinutes == parts.actualMinutes && moved.workLog == parts.workLog)
            #expect(moved.moves.last?.reason == CalendarTaskMove.reason)
            let revision = store.generation
            try store.applyCalendarMove(moved, interval: destination, version: revision)
            #expect(store.generation == revision && PlanStore(home: home).items == [moved])
        }
    }

    @Test("提交前撤权、任务快照不一致、过期版本或其他窗口写入均不能覆盖现有计划")
    func stale() throws {
        try isolated { store, home in
            try store.save(PlanItem(title: S.title, planned: first, plannedClock: S.morning), replacing: nil)
            let archive = home.appending(path: PlanArchivePolicy.file)
            let baseline = try Data(contentsOf: archive)
            let start = try #require(store.items.first)
            let target = try block(second, S.afternoon)
            let version = store.generation
            var forged = start
            forged.estimatedMinutes = S.longer
            #expect(throws: Problem.self) { try store.applyCalendarMove(forged, interval: target, version: version) }
            #expect(throws: Problem.self) { try store.applyCalendarMove(start, interval: target, version: UUID()) }
            #expect(throws: Problem.self) {
                try store.applyCalendarMove(start, interval: target, version: version) { throw PlanArchivePolicy.stale }
            }
            #expect(store.generation == version && store.items == [start])
            #expect(try Data(contentsOf: archive) == baseline)
            let other = PlanStore(home: home)
            try other.applyCalendarMove(start, interval: block(first, S.afternoon), version: other.generation)
            #expect(throws: Problem.self) { try store.applyCalendarMove(start, interval: target, version: version) }
            #expect(PlanStore(home: home).items == other.items)
        }
    }

    @Test("父任务、继承截止、已完成、取消、里程碑与未排时刻均受保护")
    func restrictions() throws {
        try isolated { store, _ in
            let parent = PlanItem(title: S.title, planned: first, due: try block(second, S.morning).start,
                                  plannedClock: S.morning)
            try store.save(parent, replacing: nil)
            try store.save(PlanItem(title: S.title, planned: first, localParentID: parent.id, plannedClock: S.morning),
                           replacing: nil)
            let target = try block(second, S.afternoon)
            for task in store.items {
                #expect(throws: Problem.self) {
                    try store.applyCalendarMove(task, interval: target, version: store.generation)
                }
            }
            let move = try CalendarTaskMove(target)
            for task in [PlanItem(title: S.title, status: .done, planned: first, completed: first, plannedClock: S.morning),
                         PlanItem(title: S.title, status: .cancelled, planned: first, plannedClock: S.morning),
                         PlanItem(title: S.title, planned: first, plannedClock: S.morning, milestone: true),
                         PlanItem(title: S.title, planned: first)] {
                #expect(throws: Problem.self) {
                    try move.applying(to: task, items: [task], catalog: nil, preferences: store.preferences)
                }
            }
        }
    }

    @Test("无法确认历史副本归属时不挪用上一次调整的估时")
    func uncertainCopy() throws {
        try isolated { store, home in
            let original = try block(first, S.morning)
            let advanced = S.snapshot(planned: try block(second, S.morning).start, past: original.end)
            try store.mergeSnapshot(S.snapshot(planned: original.start), links: [])
            let previous = try #require(store.items.first)
            try store.applyCalendarMove(previous, interval: block(first, S.morning, S.longer), version: store.generation)
            let adjusted = try #require(store.items.first)
            #expect(adjusted.estimatedMinutes == S.longer && adjusted.plannedClock == nil)
            try store.mergeSnapshot(advanced, links: [])
            let loaded = PlanStore(home: home)
            #expect(loaded.items.count == advanced.items.count)
            for item in loaded.items {
                #expect(item.estimatedMinutes == nil && item.reviewIdentity != adjusted.reviewIdentity)
                #expect(PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: loaded.catalog) == S.regular)
            }
        }
    }

    @Test("重复任务只调整当前实例，原日期、原估时和后续实例仍取自 OmniFocus")
    func recurring() throws {
        try isolated { store, home in
            let original = try block(first, S.morning).start.addingTimeInterval(S.second)
            let snapshot = S.snapshot(planned: original)
            try store.mergeSnapshot(snapshot, links: [])
            let current = try #require(store.items.first)
            let target = try block(second, S.afternoon, S.longer)
            try store.applyCalendarMove(current, interval: target, version: store.generation)
            let local = try #require(store.items.first)
            #expect(local.estimatedMinutes == S.longer && local.remotePlan == first && local.planned == second)
            #expect(local.actualMinutes == nil && local.plannedClock == S.afternoon && store.catalog == snapshot.catalog)
            try store.mergeSnapshot(snapshot, links: [])
            #expect(store.items == [local])
            var bypass = local
            bypass.estimatedMinutes = S.short
            #expect(throws: Problem.self) { try store.save(bypass, replacing: local) }
            let advanced = S.snapshot(planned: try block(second, S.morning).start, past: original)
            try store.mergeSnapshot(advanced, links: [])
            let active = try #require(store.items.first { $0.remoteID == S.id })
            let past = try #require(store.items.first { $0.remoteID == S.history })
            #expect(active.id == local.id && active.reviewIdentity != local.reviewIdentity)
            #expect(active.plannedClock == nil && active.estimatedMinutes == nil && active.moves.isEmpty)
            #expect(PlanTimeModel.effectiveEstimatedMinutes(for: active, catalog: store.catalog) == S.regular)
            #expect(past.reviewIdentity == local.reviewIdentity && past.estimatedMinutes == S.longer)
            #expect(past.plannedClock == S.afternoon && past.moves == local.moves && past.actualMinutes == nil)
            for rejected in [local, past] {
                #expect(throws: Problem.self) {
                    try store.applyCalendarMove(rejected, interval: target, version: store.generation)
                }
            }
            try store.mergeSnapshot(advanced, links: [])
            #expect(PlanStore(home: home).items == [active, past])
        }
    }

    @Test("秒级来源按显示分钟投影，恢复原时刻和时长后解除本机覆盖，推迟日期仍有效")
    func reset() throws {
        try isolated { store, home in
            let base = try block(first, S.morning)
            let original = base.start.addingTimeInterval(S.second)
            try store.mergeSnapshot(S.snapshot(planned: original, deferred: first), links: [])
            let current = try #require(store.items.first)
            let projected = try CalendarTaskMove.interval(for: current, catalog: store.catalog,
                                                          settings: store.preferences.effectiveCapacity)
            #expect(projected == base)
            let early = DateInterval(start: first.addingTimeInterval(-base.duration), duration: base.duration)
            #expect(throws: Problem.self) {
                try store.applyCalendarMove(current, interval: early, version: store.generation)
            }
            try store.applyCalendarMove(current, interval: block(first, S.afternoon, S.longer), version: store.generation)
            let changed = try #require(store.items.first)
            try store.applyCalendarMove(changed, interval: base, version: store.generation)
            #expect(PlanStore(home: home).items == [current])
        }
    }

    @Test("旧同步记录缺少估时字段时，恢复默认时长不会留下固定估时")
    func legacyEstimate() throws {
        try isolated { store, home in
            let base = try block(first, S.morning, store.preferences.effectiveCapacity.defaultBlockMinutes)
            let source = S.snapshot(planned: base.start)
            var catalog = source.catalog
            catalog.taskMeta = nil
            try store.mergeSnapshot(OmniSnapshot(items: source.items, catalog: catalog), links: [])
            let current = try #require(store.items.first)
            try store.applyCalendarMove(current, interval: block(first, S.morning, S.longer), version: store.generation)
            let changed = try #require(store.items.first)
            #expect(changed.estimatedMinutes == S.longer)
            try store.applyCalendarMove(changed, interval: base, version: store.generation)
            let loaded = PlanStore(home: home)
            #expect(loaded.items == [current] && loaded.catalog == catalog)
        }
    }

    @Test("回流恢复的来源秒数影响精确截止和日界，不改分钟级日程、估时及实际用时")
    func restoredClockBounds() throws {
        let target = try block(first, S.morning)
        let catalog = S.snapshot(planned: target.start.addingTimeInterval(S.second)).catalog
        let move = try CalendarTaskMove(target)
        let preferences = PlanPreferences()
        var task = PlanItem(title: S.title, origin: .omniFocus, planned: first, original: first,
                            due: target.end, remoteID: S.id, remotePlan: first, plannedClock: S.afternoon,
                            actualMinutes: S.recorded)
        #expect(throws: Problem.self) {
            try move.applying(to: task, items: [task], catalog: catalog, preferences: preferences)
        }
        task.due = target.end.addingTimeInterval(S.second)
        let restored = try move.applying(to: task, items: [task], catalog: catalog, preferences: preferences)
        let settings = preferences.effectiveCapacity
        #expect(try CalendarTaskMove.interval(for: restored, catalog: catalog, settings: settings) == target)
        #expect(try MeetingSchedule.interval(for: restored, catalog: catalog, settings: settings)?.end == task.due)
        #expect(restored.plannedClock == nil && restored.estimatedMinutes == nil && restored.actualMinutes == S.recorded)

        // A duration-only edit with an explicit clock must not pick up the source seconds.
        task.plannedClock = S.morning
        task.estimatedMinutes = S.longer
        task.due = target.end
        let explicit = try move.applying(to: task, items: [task], catalog: catalog, preferences: preferences)
        #expect(explicit.plannedClock == S.morning)
        #expect(try MeetingSchedule.interval(for: explicit, catalog: catalog, settings: settings) == target)

        let midnight = try block(first, S.beforeMidnight)
        let late = S.snapshot(planned: midnight.start.addingTimeInterval(S.second)).catalog
        task.due = nil
        #expect(throws: Problem.self) {
            try CalendarTaskMove(midnight).applying(to: task, items: [task], catalog: late, preferences: preferences)
        }
    }

    @Test("跨时区后同日仅调整时刻，沿用原档日期仍能投影回相同日程")
    func preservedMidnight() throws {
        let target = try block(first, S.morning)
        let oldMidnight = first.addingTimeInterval(TimeInterval(PlanClock.minutesPerHour) * GanttSlotPlan.secondsPerMinute)
        let catalog = S.snapshot(planned: target.start).catalog
        let task = PlanItem(title: S.title, origin: .omniFocus, planned: oldMidnight, original: oldMidnight,
                            remoteID: S.id, remotePlan: first, plannedClock: S.afternoon)
        let preferences = PlanPreferences()
        let moved = try CalendarTaskMove(target).applying(to: task, items: [task], catalog: catalog,
                                                          preferences: preferences)
        #expect(moved.planned == oldMidnight && moved.plannedClock == S.morning)
        let projected = try CalendarTaskMove.interval(for: moved, catalog: catalog, settings: preferences.effectiveCapacity)
        #expect(projected == target)
    }

    @Test("允许抵达午夜，拒绝越日、缺分钟、折叠时刻或跨夏令时跳变")
    func invalidTimes() throws {
        let base = try block(first, S.morning)
        let midnight = DateInterval(start: second.addingTimeInterval(-base.duration), end: second)
        try CalendarTaskMove.validate(midnight)
        for interval in [DateInterval(start: first, duration: .zero),
                         try block(first, S.morning, S.short),
                         DateInterval(start: base.start.addingTimeInterval(S.second), duration: base.duration),
                         DateInterval(start: base.start, duration: base.duration + S.second),
                         DateInterval(start: midnight.start, duration: midnight.duration + GanttSlotPlan.secondsPerMinute),
                         DateInterval(start: .distantPast, duration: base.duration)] {
            #expect(throws: Problem.self) { try CalendarTaskMove.validate(interval) }
        }
        var calendar = PlanPolicy.calendar
        let zone = try #require(TimeZone(identifier: S.pacific))
        calendar.timeZone = zone
        for components in [S.beforeGap, S.repeatedHour] {
            let date = try #require(calendar.date(from: components))
            let invalid = DateInterval(start: date, duration: base.duration)
            #expect(throws: Problem.self) { try CalendarTaskMove.validate(invalid, zone: zone) }
        }
    }
}
