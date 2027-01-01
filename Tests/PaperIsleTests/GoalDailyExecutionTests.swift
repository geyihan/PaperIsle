import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("目标行动与晨晚规划")
struct GoalDailyExecutionTests {
    private enum Sample {
        static let monday = "2026-12-21"
        static let estimate = 120, spent = 20, reserved = 60, gap = 40
        static let beforeMidnight = 20, afterMidnight = 10
        static let seconds = PlanWorkPolicy.secondsPerMinute
        static let remoteID = "goal-daily-instance"
        static let reason = "早规划安排今日行动"
        static let next = "复核第二份样本"
    }

    private func isolated(_ run: (URL, PlanStore, Date) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        try run(home, PlanStore(home: home), WeekPolicy.decode(Sample.monday))
    }

    @Test("无旗标、推迟日或截止的未排期承诺可在早规划提交，取消勾选不产生更新")
    func scheduleCommitmentOnly() throws {
        try isolated { home, store, day in
            let item = PlanItem(title: "独立复核", estimatedMinutes: Sample.estimate)
            try store.save(item, replacing: nil)
            let current = try #require(store.items.first)
            let filter = PlanFilter(scope: .day, focus: day)
            let standard = try DayRoutineModel.morning(in: store.items, today: day, catalog: nil,
                preferences: store.preferences, filter: filter)
            #expect(standard.suggestions.isEmpty)
            let snapshot = try DayRoutineModel.morning(in: store.items, today: day, catalog: nil,
                preferences: store.preferences, filter: filter, includeHierarchy: true,
                goalIdentities: [current.reviewIdentity])
            #expect(snapshot.suggestions.map(\.id) == [current.id])
            #expect(snapshot.suggestions.first?.tags == [.goalCommitment])
            let cancelled = snapshot.selectedUpdates(pickedIDs: [], carryoverActions: [:],
                today: day, reason: Sample.reason)
            #expect(cancelled.isEmpty)
            let updates = snapshot.selectedUpdates(pickedIDs: [current.id], carryoverActions: [:],
                today: day, reason: Sample.reason)
            #expect(updates.map { $0.before.id } == [current.id])
            try store.commitBatch(updates, version: store.generation)
            let reopened = PlanStore(home: home)
            let refreshed = try DayRoutineModel.morning(in: reopened.items, today: day, catalog: nil,
                preferences: reopened.preferences, filter: filter, goalIdentities: [current.reviewIdentity])
            #expect(refreshed.existing.map(\.id) == [current.id] && refreshed.suggestions.isEmpty)
            #expect(reopened.items.first?.planned == day)
        }
    }

    @Test("同一执行实例的旗标和目标合并，固定、分段、旧期或已在遗留清单中的任务不重复提交")
    func identityAndProtectedSchedules() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        let previous = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -1, to: day))
        let next = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: day)?.end)
        let flagged = PlanItem(reviewID: UUID(), title: "旗标承诺", origin: .omniFocus, remoteID: Sample.remoteID)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Sample.remoteID], parents: [:],
            tags: [], plannedDates: [:], displayOnly: [],
            completionStates: [Sample.remoteID: .init(repeating: false, past: false, modified: nil)],
            taskMeta: [Sample.remoteID: .init(flagged: true)])
        let pin = PlanItem(title: "固定事项", planned: next, due: next,
            plannedClock: PlanCapacitySettings().workdayStart, estimatedMinutes: Sample.reserved, schedulePinned: true)
        var split = PlanItem(title: "分段事项", estimatedMinutes: Sample.estimate)
        try split.setScheduleParts([.init(day: next, clock: PlanCapacitySettings().workdayStart, minutes: Sample.reserved)])
        let earlier = PlanItem(title: "昨日未完成", planned: previous)
        let items = [flagged, pin, split, earlier]
        let filter = PlanFilter(scope: .day, focus: day)
        let snapshot = try DayRoutineModel.morning(in: items, today: day, catalog: catalog,
            preferences: .init(), filter: filter, goalIdentities: Set(items.map(\.reviewIdentity)))
        #expect(snapshot.carryover.map(\.id) == [earlier.id])
        #expect(snapshot.suggestions.map(\.id) == [flagged.id])
        let tags = try #require(snapshot.suggestions.first?.tags)
        #expect(tags.contains(.flagged) && tags.contains(.goalCommitment))
        let selected = snapshot.selectedUpdates(pickedIDs: Set(items.map(\.id)), carryoverActions: [:],
            today: day, reason: Sample.reason)
        #expect(selected.map { $0.before.id } == [flagged.id])
        let old = try DayRoutineModel.morning(in: [flagged], today: day, catalog: catalog,
            preferences: .init(), filter: filter, goalIdentities: [flagged.id])
        #expect(old.suggestions.first?.tags == [.flagged])
        var narrowed = filter
        narrowed.source = .local
        let changed = try DayRoutineModel.morning(in: items, today: day, catalog: catalog,
            preferences: .init(), filter: narrowed, goalIdentities: [flagged.reviewIdentity])
        let stale = changed.selectedUpdates(pickedIDs: [flagged.id], carryoverActions: [:],
            today: day, reason: Sample.reason)
        #expect(stale.isEmpty && changed.visibleGoals.isEmpty)
    }

    @Test("晚收尾取消预览不写入，确认后仅新增 40 分钟并保留固定段，刷新无重复缺口")
    func supplementOnce() throws {
        try isolated { home, store, day in
            let now = try #require(PlanCapacitySettings().workdayEnd.exactDate(on: day))
            let next = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: day)?.end)
            let start = try #require(PlanCapacitySettings().workdayStart.exactDate(on: day))
            var item = PlanItem(title: "分段复核", estimatedMinutes: Sample.estimate)
            try item.setScheduleParts([
                .init(day: day, clock: PlanCapacitySettings().workdayStart, minutes: Sample.spent),
                .init(day: next, clock: PlanCapacitySettings().workdayStart, minutes: Sample.reserved, schedulePinned: true)
            ])
            let end = start.addingTimeInterval(TimeInterval(Sample.spent * Sample.seconds))
            try item.recordWork(.init(kind: .manual, spans: [.init(start: start, end: end)]))
            try store.save(item, replacing: nil)
            let initial = store.items
            let version = store.generation
            let batch = SmartBatchInput(source: .evening, day: next, version: version,
                omniEnabled: false, items: initial, now: now, settings: store.preferences.effectiveCapacity)
            let request = try SmartBatchPanelDraft(input: batch).request(for: batch)
            #expect(request.remaining[item.id] == Sample.estimate - Sample.spent)
            let preferences = store.preferences
            func preview() throws -> SmartBatchPlan {
                try SmartBatchPlan(request: request, now: now, feed: .init(status: .off),
                    enabled: false, readable: false, items: initial, catalog: nil,
                    preferences: preferences, dependencies: [], archive: .init(home: home))
            }
            let cancelled = try preview()
            #expect(cancelled.rows.first?.minutes == Sample.gap)
            #expect(store.generation == version && PlanStore(home: home).items == initial)
            let count = try store.commitSmartBatch(preview(), refreshed: preview(), calendarRevision: UUID(), now: now)
            #expect(count == 1)
            let saved = try #require(store.items.first)
            #expect(saved.workLog == item.workLog && saved.scheduledPartMinutes == Sample.estimate)
            for part in item.scheduleParts ?? [] { #expect(saved.scheduleParts?.contains(part) == true) }
            let result = try GoalExecutionHelper.supplementPlan(for: saved, now: now, catalog: nil,
                settings: store.preferences.effectiveCapacity)
            #expect(result.gapToScheduleMinutes == .zero)
        }
    }

    @Test("B08 三段跨两周，首周只记两段工时，次周完成不会补发原周分数")
    func splitAcrossTwoWeeks() throws {
        try isolated { home, plans, day in
            var now = day
            let goals = GoalStore(home: home, clock: { now })
            let draft = try goals.createTwelveWeekTemplateDraft(startDate: now)
            let cycle = try goals.activateCycle(draft.cycle.id)
            let windows = try GoalCycleCalendar.windows(for: cycle)
            let first = try #require(windows.first)
            let second = try #require(windows.dropFirst().first)
            let days = [first.start, first.lastDay, second.start]
            let parts = days.map { PlanSchedulePart(day: $0, clock: PlanCapacitySettings().workdayStart,
                                                    minutes: Sample.gap) }
            var task = PlanItem(title: "分三段交付", estimatedMinutes: Sample.estimate)
            try task.setScheduleParts(parts)
            try plans.save(task, replacing: nil)
            let item = try #require(plans.items.first)
            _ = try goals.linkTask(item, toGoal: draft.starterGoal.id, isPrimary: true, candidateWeekIndex: first.index)
            @MainActor func snapshots(_ week: GoalWeekWindow) throws -> [GoalTaskSnapshot] {
                let current = PlanStore(home: home)
                return try GoalStore.taskSnapshots(from: current.items, preferences: current.preferences,
                    catalog: nil, omniEnabled: false, mountedLibraryIDs: [], weekWindow: week, now: now)
            }
            let commitments = try goals.confirmCommitments(cycleID: cycle.id, weekIndex: first.index,
                drafts: [.init(goalID: draft.starterGoal.id, taskID: item.id, reviewIdentity: item.reviewIdentity)],
                tasks: snapshots(first))
            #expect(commitments.count == 1)
            for part in parts {
                let span = try part.interval(calendar: PlanPolicy.calendar)
                now = span.end
                let current = try #require(plans.items.first)
                _ = try plans.recordProgress(.init(item: current, version: plans.generation),
                    summary: "", next: "", session: .init(kind: .manual, spans: [.init(start: span.start, end: span.end)]),
                    omniEnabled: false, now: now)
            }
            let working = try #require(plans.items.first)
            try plans.save(PlanWorkflow.updating(working, status: .done, now: now), replacing: working)
            let prior = try snapshots(first)
            let later = try snapshots(second)
            #expect(prior.first?.actualSecondsInWeek == (Sample.estimate - Sample.gap) * Sample.seconds)
            #expect(later.first?.actualSecondsInWeek == Sample.gap * Sample.seconds)
            #expect(later.first?.isCompleted == true)
            let result = try goals.settleWeek(cycleID: cycle.id, weekIndex: first.index, tasks: prior)
            #expect(result.fulfilledCount == 0 && result.totalCount == 1)
            let next = try GoalSettlementEngine.evaluateWeek(cycle: cycle, weekIndex: second.index,
                commitments: commitments, settlement: nil, tasks: later, now: now)
            #expect(next.state == .uncommitted)
        }
    }

    @Test("只写下一步后取消排期，文字仍在且工时为零，跨周补录按原始时段归集")
    func textThenBackfill() throws {
        try isolated { home, store, day in
            let cycle = GoalCycle(title: "跨周", timeZoneID: TimeZone.current.identifier,
                startWeekKey: Sample.monday, executionWeeks: 4)
            let weeks = try GoalCycleCalendar.windows(for: cycle)
            let first = try #require(weeks.first)
            let second = try #require(weeks.dropFirst().first)
            try store.save(PlanItem(title: "核对文章", estimatedMinutes: Sample.estimate), replacing: nil)
            let item = try #require(store.items.first)
            let saved = try store.recordProgress(.init(item: item, version: store.generation),
                summary: "", next: Sample.next, omniEnabled: false, now: day)
            let input = SmartBatchInput(source: .evening, day: day, version: store.generation,
                omniEnabled: false, items: [saved], now: day)
            let request = try SmartBatchPanelDraft(input: input).request(for: input)
            let preview = try SmartBatchPlan(request: request, now: day, feed: .init(status: .off),
                enabled: false, readable: false, items: store.items, catalog: nil,
                preferences: store.preferences, dependencies: [], archive: .init(home: home))
            #expect(preview.count == 1)
            let restored = PlanStore(home: home)
            let untouched = try #require(restored.items.first)
            #expect(untouched.latestProgress?.next == Sample.next && untouched.actualSeconds == .zero)
            #expect(untouched.planned == nil && untouched.scheduleParts == nil)
            let start = second.start.addingTimeInterval(-TimeInterval(Sample.beforeMidnight * Sample.seconds))
            let end = second.start.addingTimeInterval(TimeInterval(Sample.afterMidnight * Sample.seconds))
            let logged = try restored.recordProgress(.init(item: untouched, version: restored.generation),
                summary: "", next: "", session: .init(kind: .manual, spans: [.init(start: start, end: end)]),
                omniEnabled: false, now: end)
            #expect(logged.latestProgress?.next == Sample.next)
            let reread = PlanStore(home: home)
            let seconds = try [first, second].map { week in
                try GoalStore.taskSnapshots(from: reread.items, preferences: reread.preferences, catalog: nil,
                    omniEnabled: false, mountedLibraryIDs: [], weekWindow: week, now: end)
                    .reduce(0) { $0 + $1.actualSecondsInWeek }
            }
            #expect(seconds == [Sample.beforeMidnight * Sample.seconds, Sample.afterMidnight * Sample.seconds])
        }
    }

    @Test("插单预览以本周真实可用时段计算，保留固定安排，取消不改任务")
    func interruption() throws {
        try isolated { home, store, day in
            let horizon = try #require(PlanPolicy.calendar.dateInterval(of: .weekOfYear, for: day))
            let settings = store.preferences.effectiveCapacity
            let friday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 4, to: day))
            let end = try #require(settings.workdayEnd.exactDate(on: friday))
            let now = end.addingTimeInterval(-TimeInterval(Sample.reserved * Sample.seconds))
            let half = Sample.reserved / 2
            let start = now.addingTimeInterval(TimeInterval(half * Sample.seconds))
            let task = PlanItem(title: "独立复现", estimatedMinutes: Sample.reserved)
            let pinned = PlanItem(title: "固定时段", planned: friday, plannedClock: settings.workdayStart,
                                  estimatedMinutes: Sample.reserved, schedulePinned: true)
            try store.save(task, replacing: nil)
            try store.save(pinned, replacing: nil)
            let items = store.items
            let original = try #require(items.first { $0.id == task.id })
            let version = store.generation
            let commitment = GoalWeekCommitment(cycleID: UUID(), weekIndex: 1, weekKey: Sample.monday,
                goalID: UUID(), goalVersion: 1, taskID: original.id, reviewIdentity: original.reviewIdentity,
                origin: .local, confirmedAt: day, effectiveStart: day, effectiveEnd: horizon.end,
                cycleTimeZoneID: TimeZone.current.identifier)
            let feed = CalendarBusyFeed.Result(status: .ready,
                spans: [.init(start: start, end: end, isAllDay: false)])
            let result = try GoalDayAvailability.preview(item: original, commitment: commitment, now: now,
                version: version, items: items, visibleIDs: Set(items.map(\.id)), catalog: nil,
                preferences: store.preferences, dependencies: [], feed: feed, omniEnabled: false,
                calendarEnabled: true, readable: true)
            #expect(result.remainingAvailableMinutes == half && result.shortfallMinutes == half)
            #expect(result.protectedPinnedTaskIDs.contains(pinned.id) && result.movableFlexibleTaskIDs.isEmpty)
            #expect(store.generation == version && PlanStore(home: home).items == items)
        }
    }
}
