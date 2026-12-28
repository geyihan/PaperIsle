import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("统一计划中心的分段排期与实际用时")
@MainActor
struct PlanSessionIntegrationTests {
    private enum Sample {
        static let start = "2025-02-10"
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let evening = PlanClock(hour: 19, minute: .zero)
        static let estimate = 180, first = 40, second = 60, third = 80, legacy = 12
        static let reason = "调整时段"
        static let title = "装饰器练习"
        static let remoteID = "sample-task"
    }

    private struct Header: Decodable { let schema: Int }
    private typealias S = Sample
    private typealias Policy = PlanArchivePolicy

    private func isolated(_ run: (PlanStore, URL, URL) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        try run(PlanStore(home: home), home, home.appending(path: Policy.file))
    }

    private func parts() throws -> [PlanSchedulePart] {
        let monday = try WeekPolicy.decode(S.start)
        let wednesday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 2, to: monday))
        let saturday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 5, to: monday))
        return [.init(day: monday, clock: S.morning, minutes: S.first),
                .init(day: wednesday, clock: S.evening, minutes: S.second),
                .init(day: saturday, clock: S.morning, minutes: S.third)]
    }

    private func session(_ part: PlanSchedulePart) throws -> PlanWorkSession {
        let interval = try part.interval()
        return .init(kind: .manual, spans: [.init(start: interval.start, end: interval.end)])
    }

    private func page(_ store: PlanStore, week: Date) throws -> PlanCalendarSnapshot {
        let request = PlanRequest(version: store.generation, restricted: false,
                                  filter: .init(scope: .week, focus: week), omniEnabled: false,
                                  projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(),
                                  zone: .current, today: week, timeline: true, backlog: .unscheduled, onlyUnfinished: true)
        return try PlanCalendarSnapshot(request: request, items: store.items, preferences: store.preferences,
                                        libraries: [:], catalog: store.catalog, dependencies: store.dependencies,
                                        calendar: .init(status: .off))
    }

    @Test("三天安排一项任务，实际投入不会预填、重复或自动完成")
    func oneTaskThreeDays() throws {
        try isolated { store, home, file in
            let task = PlanItem(title: S.title, estimatedMinutes: S.estimate)
            try store.save(task, replacing: nil)
            let original = try Data(contentsOf: file)
            let plan = try parts()
            var current = try store.saveScheduleParts(plan, for: task, version: store.generation, reason: S.reason)
            #expect(current.actualMinutes == nil && current.scheduledPartMinutes == S.estimate)
            let image = try page(store, week: plan[0].day)
            #expect(image.projection.stats.total == 1 && image.projection.count == 1)
            #expect(image.visibleRows == [current] && image.unfinishedCount == 1)
            #expect(image.visibleDays.filter { !$0.items.isEmpty }.map(\.date) == plan.map(\.day))
            for part in plan {
                let blocks = try #require(image.timeline[part.day]?.timedBlocks)
                #expect(blocks.map(\.durationMinutes) == [part.minutes])
                current = try store.recordWork(session(part), for: current, version: store.generation)
            }
            #expect(current.actualMinutes == S.estimate && current.isUnfinished)
            #expect(current.workLog?.sessions.count == plan.count)
            let backup = home.appending(path: PlanSessionUpgradeBackup.file)
            #expect(try Data(contentsOf: backup) == original)
            #expect(try JSONDecoder().decode(Header.self, from: Data(contentsOf: file)).schema == Policy.sessionSchema)
            let reopened = PlanStore(home: home)
            #expect(reopened.items == [current])
            var done = current
            done.status = .done
            done.completed = try plan[2].interval().end
            try reopened.save(done, replacing: current)
            let finished = try page(reopened, week: plan[0].day)
            #expect(finished.visibleRows.isEmpty && finished.unfinishedCount == .zero)
            #expect(finished.projection.stats.finished == 1 && finished.projection.stats.onTime == 1)
        }
    }

    @Test("跨周后同日两段分别显示，键盘和统计只认一个任务，普通改期不会覆盖分段")
    func acrossWeeks() throws {
        try isolated { store, _, file in
            var plan = try parts()
            let next = try #require(PlanPolicy.calendar.date(byAdding: .weekOfYear, value: 1, to: plan[0].day))
            plan[1].day = next
            plan[2].day = next
            let task = PlanItem(title: S.title, estimatedMinutes: S.estimate)
            try store.save(task, replacing: nil)
            let stale = store.generation
            let current = try store.saveScheduleParts(plan, for: task, version: stale, reason: S.reason)
            let filter = PlanFilter(scope: .week, focus: next)
            for bucket in [WeekBacklogModel.Filter.overdue, .dueSoon] {
                var dated = current
                dated.due = PlanPolicy.calendar.date(byAdding: .day, value: 1, to: next)
                let backlog = try WeekBacklogModel.items(in: [dated], weekStart: next, today: next, filter: bucket,
                    catalog: nil, preferences: store.preferences, planFilter: filter)
                #expect(backlog.isEmpty)
            }
            let day = PlanFilter(scope: .day, focus: next).interval
            #expect(OmniTodayIndex.group(for: current, schedule: nil, at: next, day: day) == .planned)
            let image = try page(store, week: next)
            let blocks = try #require(image.timeline[next]?.timedBlocks)
            #expect(blocks.map(\.durationMinutes) == [S.third, S.second])
            #expect(image.projection.rows == [current] && image.projection.stats.total == 1)
            #expect(image.keyboardRows(timelineIDs: [task.id]) == [current])
            let bytes = try Data(contentsOf: file)
            #expect(throws: Problem.self) {
                try store.saveScheduleParts([], for: current, version: stale, reason: S.reason)
            }
            #expect(throws: Problem.self) {
                try store.quickMove(current, to: nil, reason: S.reason, version: store.generation)
            }
            #expect(throws: Problem.self) {
                try store.updateTimeBlock(current, day: next, clock: S.evening, estimatedMinutes: S.first,
                                          reason: S.reason, version: store.generation)
            }
            #expect(try Data(contentsOf: file) == bytes)
            let cleared = try store.saveScheduleParts([], for: current, version: store.generation, reason: S.reason)
            #expect(cleared.planned == nil && cleared.plannedClock == nil && cleared.scheduleParts == nil)
        }
    }

    @Test("补录与另一任务交叉失败不改档，重复提交幂等，撤销恢复旧累计")
    func globalConflict() throws {
        try isolated { store, home, file in
            let task = PlanItem(title: S.title, actualMinutes: S.legacy)
            let other = PlanItem(title: "修订笔记")
            try store.save(task, replacing: nil)
            try store.save(other, replacing: nil)
            let slot = try parts()[0]
            let first = try session(slot)
            let current = try store.recordWork(first, for: task, version: store.generation)
            let actual = try #require(current.workLog)
            #expect(current.actualMinutes == S.legacy + S.first)
            let interval = try slot.interval()
            #expect(actual.seconds(in: interval) == S.first * PlanWorkPolicy.secondsPerMinute)
            let bytes = try Data(contentsOf: file)
            let version = store.generation
            let replay = try store.recordWork(first, for: current, version: version)
            #expect(replay == current && store.generation == version)
            var overlap = slot
            overlap.clock = PlanClock(hour: S.morning.hour, minute: S.first / 2)
            #expect(throws: Problem.self) {
                try store.recordWork(session(overlap), for: other, version: version)
            }
            #expect(throws: Problem.self) { try store.save(task, replacing: current) }
            #expect(try Data(contentsOf: file) == bytes)
            let reopened = PlanStore(home: home)
            let restored = try reopened.removeWork(first.id, for: current, version: reopened.generation)
            #expect(restored == task && restored.workLog == nil)
            #expect(try reopened.recordWork(first, for: other, version: reopened.generation).actualMinutes == S.first)
        }
    }

    @Test("上级精确截止时间限制最后一段的结束时刻")
    func parentDeadline() throws {
        try isolated { store, _, file in
            let plan = try parts()
            let last = try plan[2].interval()
            let deadline = last.start.addingTimeInterval(last.duration / 2)
            let parent = PlanItem(title: "整理资料", due: deadline)
            let child = PlanItem(title: S.title, localParentID: parent.id)
            try store.save(parent, replacing: nil)
            try store.save(child, replacing: nil)
            let bytes = try Data(contentsOf: file)
            #expect(throws: Problem.self) {
                try store.saveScheduleParts(plan, for: child, version: store.generation, reason: S.reason)
            }
            #expect(try Data(contentsOf: file) == bytes)
            let valid = Array(plan.dropLast())
            let saved = try store.saveScheduleParts(valid, for: child, version: store.generation, reason: S.reason)
            #expect(saved.scheduleParts == valid)
        }
    }

    @Test("含外部目录时重载保留本地分段与外部任务的实际投入")
    func syncedArchive() throws {
        try isolated { store, home, file in
            let record = OmniPlanRecord(id: S.remoteID, title: "核对资料", project: ActionFixture.facet,
                                        tags: [], planned: nil, due: nil, completed: nil, status: .open)
            let catalog = ActionFixture.catalog([ActionFixture.item(record.id)])
            try store.mergeSnapshot(OmniSnapshot(items: [record], catalog: catalog), links: [])
            let remote = try #require(store.items.first)
            let local = PlanItem(title: S.title)
            try store.save(local, replacing: nil)
            let plan = try parts()
            let scheduled = try store.saveScheduleParts(plan, for: local, version: store.generation, reason: S.reason)
            let logged = try store.recordWork(session(plan[0]), for: remote, version: store.generation)
            #expect(try JSONDecoder().decode(Header.self, from: Data(contentsOf: file)).schema == Policy.syncedSessionSchema)
            let restored = PlanStore(home: home)
            #expect(restored.catalog != nil && restored.items.contains(scheduled) && restored.items.contains(logged))
            #expect(throws: Problem.self) {
                try restored.saveScheduleParts(plan, for: logged, version: restored.generation, reason: S.reason)
            }
        }
    }
}
