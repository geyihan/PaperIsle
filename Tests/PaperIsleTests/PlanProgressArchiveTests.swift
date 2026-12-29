import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("任务进展归档与重复实例隔离")
struct PlanProgressArchiveTests {
    private typealias Policy = PlanArchivePolicy
    private typealias F = ActionFixture
    private struct Header: Decodable { let schema: Int }
    private enum Sample {
        static let task = "复习课程", other = "整理笔记"
        static let summary = "已完成练习", next = "核对错题", revision = "已核对练习"
        static let source = "cycle", copy = "cycle.0", another = "cycle.1"
        static let day = PlanPolicy.calendar.startOfDay(for: ActionFixture.now)
    }
    private typealias S = Sample

    private func isolated(_ body: (PlanStore, URL, URL, URL) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try body(PlanStore(home: home), home, home.appending(path: Policy.file),
                 home.appending(path: PlanProgressUpgradeBackup.file))
    }

    @discardableResult
    private func record(_ item: PlanItem, in store: PlanStore, version: UUID? = nil) throws -> PlanItem {
        try store.recordProgress(.init(item: item, version: version ?? store.generation),
                                 summary: S.summary, next: S.next, omniEnabled: item.origin == .omniFocus,
                                 now: F.now)
    }

    @Test("首次进展保存原档，后续修改不覆盖备份，回退可读取固定排期")
    func upgradeAndRollback() throws {
        try isolated { store, home, file, backup in
            try store.save(PlanItem(title: S.task, planned: S.day, schedulePinned: true), replacing: nil)
            let before = try #require(store.items.first)
            let original = try Data(contentsOf: file)
            #expect(try JSONDecoder().decode(Header.self, from: original).schema == Policy.pinSchema)
            let logged = try record(before, in: store)
            #expect(try Data(contentsOf: backup) == original)
            #expect(try JSONDecoder().decode(Header.self, from: Data(contentsOf: file)).schema == Policy.progressSchema)
            let disk = PlanStore(home: home)
            #expect(disk.items == [logged] && logged.schedulePinned == true && logged.actualSeconds == .zero)
            let entry = try #require(logged.latestProgress)
            let edited = try disk.recordProgress(.init(item: logged, version: disk.generation),
                                                 summary: S.revision, next: S.next, editing: entry.id,
                                                 omniEnabled: false, now: F.now)
            #expect(edited.latestProgress?.summary == S.revision)
            #expect(try Data(contentsOf: backup) == original)
            #expect(PlanStore(home: home).items == [edited])
            try Data(contentsOf: backup).write(to: file, options: .atomic)
            #expect(PlanStore(home: home).items == [before])
        }
    }

    @Test("升级备份不可写时原计划、版本和进展都保持不变")
    func failedBackup() throws {
        try isolated { store, _, file, backup in
            let item = PlanItem(title: S.task)
            try store.save(item, replacing: nil)
            let original = try Data(contentsOf: file)
            let version = store.generation
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try record(item, in: store) }
            #expect(store.generation == version && store.items == [item])
            #expect(try Data(contentsOf: file) == original)
        }
    }

    @Test("内存版本或其他窗口的磁盘版本变化均拒绝写入，不创建升级备份")
    func staleRequest() throws {
        try isolated { store, home, file, backup in
            let item = PlanItem(title: S.task)
            try store.save(item, replacing: nil)
            let version = store.generation
            try store.save(PlanItem(title: S.other), replacing: nil)
            #expect(throws: Problem.self) { try record(item, in: store, version: version) }
            let writer = PlanStore(home: home)
            var updated = item
            updated.note = S.revision
            try writer.save(updated, replacing: item)
            let latest = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try record(item, in: store) }
            #expect(try Data(contentsOf: file) == latest)
            #expect(!FileManager.default.fileExists(atPath: backup.path))
        }
    }

    private func snapshot(_ day: Date, history: [String] = [], repeating: Bool = true) -> OmniSnapshot {
        let ids = [S.source] + history
        var catalog = F.catalog(ids.map(F.item))
        let records = ids.map { id in
            let past = id != S.source
            let planned = past ? S.day : day
            catalog.plannedDates?[id] = planned
            catalog.completionStates?[id] = .init(repeating: repeating, past: past, modified: nil)
            return OmniPlanRecord(id: id, title: S.task, project: F.facet, tags: [], planned: planned,
                                  due: nil, completed: past ? F.now : nil, status: past ? .completed : .open)
        }
        return OmniSnapshot(items: records, catalog: catalog)
    }

    @Test("仅有文字的进展归原执行，拒绝歧义副本、历史写入和旧执行重放")
    func recurringProgress() throws {
        try isolated { store, home, file, backup in
            try store.mergeSnapshot(snapshot(S.day), links: [])
            let original = try Data(contentsOf: file)
            let item = try #require(store.items.first)
            let logged = try record(item, in: store)
            let saved = try Data(contentsOf: file)
            #expect(try Data(contentsOf: backup) == original)
            #expect(try JSONDecoder().decode(Header.self, from: saved).schema == Policy.syncedProgressSchema)
            let tomorrow = try #require(TaskBoardPeriod(focus: S.day).shifting(WeekPolicy.next))
            let ambiguous = snapshot(tomorrow, history: [S.copy, S.another])
            #expect(throws: Problem.self) { try store.mergeSnapshot(ambiguous, links: []) }
            #expect(try Data(contentsOf: file) == saved)
            let advanced = snapshot(tomorrow, history: [S.copy])
            try store.mergeSnapshot(advanced, links: [])
            try store.mergeSnapshot(advanced, links: [])
            let disk = PlanStore(home: home)
            let past = try #require(disk.items.first { $0.remoteID == S.copy })
            let current = try #require(disk.items.first { $0.remoteID == S.source })
            #expect(past.reviewIdentity == logged.reviewIdentity && past.progressLog == logged.progressLog)
            #expect(current.id == logged.id && current.reviewIdentity != logged.reviewIdentity)
            #expect(current.progressLog == nil && past.actualSeconds == .zero && current.actualSeconds == .zero)
            let rolled = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try record(past, in: disk) }
            #expect(throws: Problem.self) { try record(logged, in: disk) }
            #expect(try Data(contentsOf: file) == rolled)
        }
    }

    @Test("失联副本仅有文字进展仍受保护，不能清理或误算工时")
    func protectMissing() throws {
        try isolated { store, home, _, _ in
            try store.mergeSnapshot(snapshot(S.day, repeating: false), links: [])
            let logged = try record(try #require(store.items.first), in: store)
            try store.mergeSnapshot(.init(items: [], catalog: F.catalog([])), links: [])
            let disk = PlanStore(home: home)
            let missing = try #require(disk.items.first)
            #expect(missing.missing && missing.progressLog == logged.progressLog)
            #expect(missing.workLog == nil && missing.actualMinutes == nil && missing.note.isEmpty)
            let review = try OmniMissingCleanup.Review(items: disk.items, weeks: [], links: [], version: disk.generation)
            #expect(review.rows.first?.protection != nil)
            #expect(throws: Problem.self) { try review.preview(selection: [missing.id]) }
            #expect(throws: Problem.self) { try record(missing, in: disk) }
        }
    }
}
