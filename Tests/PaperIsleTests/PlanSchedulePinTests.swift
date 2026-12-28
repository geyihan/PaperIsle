import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("固定排期与本机计划归档")
struct PlanSchedulePinTests {
    private enum Sample {
        static let day = "2025-02-10"
        static let start = PlanClock(hour: 10, minute: .zero)
        static let evening = PlanClock(hour: 19, minute: .zero)
        static let task = "学习单元测试"
        static let prepare = "阅读资料", recap = "整理学习笔记"
        static let reason = "手动调整"
        static let remoteID = "example-plan-task"
        static let duration = 45
        static let next = 1
    }
    private typealias S = Sample
    private typealias Policy = PlanArchivePolicy
    private struct Header: Decodable { let schema: Int }
    private struct InconsistentArchive: Encodable {
        let schema: Int
        let items: [PlanItem]
        let preferences = PlanPreferences()
        let weeks = [WeekSnapshot]()
    }
    private let day: Date
    private let tomorrow: Date

    init() throws {
        let day = try WeekPolicy.decode(S.day)
        self.day = day
        tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: S.next, to: day))
    }

    private func isolated(_ run: (PlanStore, URL, URL, URL) throws -> Void) throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        try run(PlanStore(home: home), home, home.appending(path: Policy.file),
                home.appending(path: PlanPinUpgradeBackup.file))
    }

    @Test("首次固定保留原档，重载与手动改期不丢标记，清空排期后不再固定")
    func pinAndClear() throws {
        try isolated { store, home, file, backup in
            try store.save(PlanItem(title: S.task, planned: day, plannedClock: S.start), replacing: nil)
            let before = try #require(store.items.first)
            let bytes = try Data(contentsOf: file)
            let version = store.generation
            try store.toggleSchedulePin(before, partID: nil, version: version)
            let locked = try #require(store.items.first)
            var expected = before
            expected.schedulePinned = true
            #expect(locked == expected)
            #expect(try Data(contentsOf: backup) == bytes)
            #expect(try JSONDecoder().decode(Header.self, from: Data(contentsOf: file)).schema == Policy.pinSchema)
            let reopened = PlanStore(home: home)
            #expect(reopened.items == [locked])
            #expect(throws: Problem.self) { try store.toggleSchedulePin(before, partID: nil, version: version) }
            #expect(throws: Problem.self) {
                try reopened.toggleSchedulePin(locked, partID: UUID(), version: reopened.generation)
            }
            try reopened.quickMove(locked, to: tomorrow, reason: S.reason, version: reopened.generation)
            let moved = try #require(reopened.items.first)
            #expect(moved.schedulePinned == true && moved.planned == tomorrow)
            let draft = PlanTaskInspectorDraft(moved, version: reopened.generation)
            draft.setDay(nil)
            #expect(try draft.form.checked().schedulePinned == nil)
            try reopened.quickMove(moved, to: nil, reason: S.reason, version: reopened.generation)
            let cleared = try #require(reopened.items.first)
            #expect(cleared.planned == nil && cleared.schedulePinned == nil)
            #expect(throws: Problem.self) {
                try reopened.toggleSchedulePin(cleared, partID: nil, version: reopened.generation)
            }
            try reopened.quickMove(cleared, to: day, reason: S.reason, version: reopened.generation)
            let again = try #require(reopened.items.first)
            try reopened.toggleSchedulePin(again, partID: nil, version: reopened.generation)
            #expect(try Data(contentsOf: backup) == bytes)
            // Simulate rollback inside this isolated directory using the actual saved bytes.
            try Data(contentsOf: backup).write(to: file, options: .atomic)
            #expect(PlanStore(home: home).items == [before])
        }
    }

    @Test("分段只固定选中的时段，解锁不改变排期、用时或历史")
    func segmentPin() throws {
        try isolated { store, home, file, backup in
            let task = PlanItem(title: S.task)
            try store.save(task, replacing: nil)
            let first = PlanSchedulePart(day: day, clock: S.start, minutes: S.duration)
            let second = PlanSchedulePart(day: tomorrow, clock: S.evening, minutes: S.duration)
            let plan = try store.saveScheduleParts([first, second], for: task, version: store.generation,
                                                   reason: S.reason)
            let span = try first.interval()
            let session = PlanWorkSession(kind: .manual, spans: [.init(start: span.start, end: span.end)])
            let logged = try store.recordWork(session, for: plan, version: store.generation)
            let bytes = try Data(contentsOf: file)
            #expect(throws: Problem.self) {
                try store.toggleSchedulePin(logged, partID: nil, version: store.generation)
            }
            #expect(throws: Problem.self) {
                try store.toggleSchedulePin(logged, partID: UUID(), version: store.generation)
            }
            try store.toggleSchedulePin(logged, partID: second.id, version: store.generation)
            let pinned = try #require(store.items.first)
            var fixed = second
            fixed.schedulePinned = true
            #expect(pinned.scheduleParts == [first, fixed] && pinned.schedulePinned == nil)
            #expect(pinned.workLog == logged.workLog && pinned.actualMinutes == S.duration)
            #expect(try Data(contentsOf: backup) == bytes)
            let reopened = PlanStore(home: home)
            try reopened.toggleSchedulePin(pinned, partID: second.id, version: reopened.generation)
            #expect(reopened.items == [logged])
            #expect(try JSONDecoder().decode(Header.self, from: Data(contentsOf: file)).schema == Policy.sessionSchema)
        }
    }

    @Test("已固定的单段转换保留首段标志，明确解锁和删除时段正常清除")
    func splitPinnedTask() throws {
        var task = PlanItem(title: S.task, planned: day, plannedClock: S.start, schedulePinned: true)
        let first = PlanSchedulePart(day: day, clock: S.start, minutes: S.duration)
        let second = PlanSchedulePart(day: tomorrow, clock: S.evening, minutes: S.duration)
        var unlocked = task
        var release = first
        release.schedulePinned = false
        try unlocked.setScheduleParts([release, second])
        #expect(!unlocked.hasSchedulePin)
        var reordered = task
        var held = second
        held.schedulePinned = true
        try reordered.setScheduleParts([held, first])
        #expect(reordered.scheduleParts == [first, held])
        try task.setScheduleParts([second, first])
        #expect(task.schedulePinned == nil && task.scheduleParts?.first?.schedulePinned == true)
        #expect(task.scheduleParts?.last == second)
        var invalid = task
        invalid.schedulePinned = true
        #expect(throws: Problem.self) { try invalid.validate() }
        try task.setScheduleParts([])
        #expect(!task.hasSchedulePin && task.planned == nil)
    }

    @Test("晨间与收尾保留固定项的统计，甘特连带改期跳过该项及后继")
    func automaticPlans() throws {
        let before = PlanItem(title: S.prepare, planned: day)
        let held = PlanItem(title: S.task, planned: day, due: tomorrow, plannedClock: S.start,
                            estimatedMinutes: S.duration, schedulePinned: true)
        let followUp = PlanItem(title: S.recap, planned: tomorrow)
        let filter = PlanFilter(scope: .day, focus: day)
        let morning = try DayRoutineModel.morning(in: [held], today: day, catalog: nil,
                                                 preferences: .init(), filter: filter)
        #expect(morning.existing == [held] && morning.suggestions.isEmpty)
        let evening = try DayRoutineModel.eveningSummary(in: [held], today: day, catalog: nil,
                                                        preferences: .init(), filter: filter)
        #expect(evening.remainingToday == [held] && evening.movable.isEmpty)
        #expect(evening.totalEstimatedMinutes == S.duration)
        let previous = try DayRoutineModel.morning(in: [held], today: tomorrow, catalog: nil,
                                                  preferences: .init(), filter: filter)
        #expect(previous.carryover == [held] && previous.suggestions.isEmpty)
        let urgent = try DayRoutineModel.morning(in: [held], today: tomorrow, catalog: nil,
                                                preferences: .init(), filter: filter, timeline: true)
        #expect(urgent.suggestions.map(\.item) == [held])
        let items = [before, held, followUp]
        let graph = GanttDependencyGraph(items: items, catalog: nil, explicit: [
            PlanDependency(predecessorID: before.id, successorID: held.id),
            PlanDependency(predecessorID: held.id, successorID: followUp.id)
        ])
        let preview = graph.cascadePreview(from: before.id, newEstimatedEnd: day, items: items,
                                           catalog: nil, settings: .init())
        #expect(!preview.blocked && preview.localChanges.isEmpty)
        #expect(preview.impacts.contains { $0.item == followUp && $0.dependsOnSkipped })
        #expect(GanttMove.Access(catalog: nil, items: items).canMove(held))
    }

    @Test("首次升级备份无法写入时原档和版本保持不变")
    func failedBackup() throws {
        try isolated { store, _, file, backup in
            try store.save(PlanItem(title: S.task, planned: day), replacing: nil)
            let task = try #require(store.items.first)
            let before = try Data(contentsOf: file)
            let version = store.generation
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try store.toggleSchedulePin(task, partID: nil, version: version) }
            #expect(store.generation == version && store.items == [task])
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test("固定字段与旧格式、排期或同步目录不一致时拒绝读取并保留原文件")
    func invalidArchives() throws {
        try isolated { _, home, file, _ in
            let pinned = PlanItem(title: S.task, planned: day, original: day, plannedClock: S.start,
                                  schedulePinned: true)
            let undated = PlanItem(title: S.task, schedulePinned: true)
            let inconsistent = [
                InconsistentArchive(schema: Policy.scheduledSchema, items: [pinned]),
                InconsistentArchive(schema: Policy.pinSchema, items: [undated]),
                InconsistentArchive(schema: Policy.syncedPinSchema, items: [pinned])
            ]
            for record in inconsistent {
                let bytes = try JSONEncoder().encode(record)
                try bytes.write(to: file, options: .atomic)
                let reopened = PlanStore(home: home)
                #expect(reopened.issue != nil && reopened.items.isEmpty)
                #expect(try Data(contentsOf: file) == bytes)
            }
        }
    }

    @Test("外部任务固定只影响本机，同步目录可重载，外部计划清空时同时解除")
    func remotePin() throws {
        try isolated { store, home, file, backup in
            func snapshot(_ date: Date?) -> OmniSnapshot {
                let record = OmniPlanRecord(id: S.remoteID, title: S.task, project: ActionFixture.facet,
                                            tags: [], planned: date, due: nil, completed: nil, status: .open)
                var catalog = ActionFixture.catalog([ActionFixture.item(S.remoteID)])
                catalog.plannedDates?[S.remoteID] = date
                return OmniSnapshot(items: [record], catalog: catalog)
            }
            let instant = try #require(S.start.exactDate(on: day))
            try store.mergeSnapshot(snapshot(instant), links: [])
            let before = try Data(contentsOf: file)
            let remote = try #require(store.items.first)
            var pinned = remote
            pinned.schedulePinned = true
            try store.save(pinned, replacing: remote)
            #expect(try JSONDecoder().decode(Header.self, from: Data(contentsOf: file)).schema == Policy.syncedPinSchema)
            #expect(try Data(contentsOf: backup) == before)
            let reopened = PlanStore(home: home)
            #expect(reopened.items == [pinned] && reopened.catalog == store.catalog)
            try reopened.mergeSnapshot(snapshot(instant), links: [])
            #expect(reopened.items.first?.schedulePinned == true)
            try reopened.mergeSnapshot(snapshot(nil), links: [])
            let cleared = try #require(reopened.items.first)
            #expect(cleared.schedulePinned == nil && cleared.planned == nil)
        }
    }
}
