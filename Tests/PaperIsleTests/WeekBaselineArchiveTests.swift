import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("周初计划独立归档与写入保护")
struct WeekBaselineArchiveTests {
    private enum Fixture {
        static let monday = "2026-12-28"
        static let title = "章节练习", nextTitle = "整理练习笔记", remoteTitle = "例行检查"
        static let remoteID = "weeklyCheck"
        static let notes = WeekNotes(summary: "保留手写复盘", improvements: "核对错题")
        static let reason = "等待练习材料"
        static let estimate = 45, revised = 75
        static let start = PlanClock(hour: 9, minute: .zero)
        static let damaged = Data("{".utf8)
        static let target = "original.json"
        static let privateMode = 0o600
    }

    @MainActor
    private final class Clock {
        var now: Date
        init(_ date: Date) { now = date }
    }

    private func isolated(_ run: (URL, Date, Date) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try WeekPolicy.decode(Fixture.monday)
        let next = try #require(WeekPolicy.shift(first, by: WeekPolicy.next))
        try run(home, first, next)
    }

    private func task(_ day: Date) -> PlanItem {
        PlanItem(title: Fixture.title, planned: day, plannedClock: Fixture.start,
                 estimatedMinutes: Fixture.estimate)
    }

    private func baseline(_ home: URL, for day: Date) throws -> WeekBaseline {
        let weeks = try WeekBaselineArchive(home: home).read().weeks
        let matching = weeks.filter { $0.week == WeekPolicy.key(day) }
        let result = try #require(matching.first)
        #expect(matching.dropFirst().isEmpty)
        return result
    }

    @Test("打开已有排期时保存首版，不改计划或手写快照，改期和重载后仍保留原估时")
    func firstReadPreservesPlanAndReview() throws {
        try isolated { home, first, next in
            let seed = PlanStore(home: home)
            try seed.save(task(first), replacing: nil)
            try seed.saveWeek(start: first, notes: Fixture.notes, version: seed.generation)
            let planPath = home.appending(path: PlanArchivePolicy.file)
            let weekPath = home.appending(path: WeekBaselinePolicy.file)
            let original = try Data(contentsOf: planPath)
            #expect(!FileManager.default.fileExists(atPath: weekPath.path))
            let store = PlanStore(home: home, weekClock: { first })
            let saved = try #require(store.items.first)
            let captured = try baseline(home, for: first)
            #expect(captured.capturedAt == first)
            #expect(captured.entries.map(\.id) == [saved.reviewIdentity])
            #expect(captured.entries.first?.estimate == Fixture.estimate)
            #expect(captured.entries.first?.minutes == Fixture.estimate)
            #expect(try Data(contentsOf: planPath) == original)
            #expect(store.weeks == seed.weeks && store.weeks.first?.notes == Fixture.notes)
            let frozen = try Data(contentsOf: weekPath)
            var moved = saved
            moved.planned = next
            moved.estimatedMinutes = Fixture.revised
            try store.save(moved, replacing: saved, reason: Fixture.reason)
            store.captureWeekIfNeeded()
            store.reload()
            let reopened = PlanStore(home: home, weekClock: { first })
            #expect(reopened.items.first?.planned == next)
            #expect(reopened.items.first?.estimatedMinutes == Fixture.revised)
            #expect(reopened.weeks == seed.weeks)
            #expect(try Data(contentsOf: weekPath) == frozen)
        }
    }

    @Test("滚动留存只淘汰最早周，旧预览失效，时钟回退不能挤掉较新记录")
    func retention() throws {
        try isolated { home, first, second in
            let archive = WeekBaselineArchive(home: home)
            let empty = try archive.read()
            let count = WeekBaselinePolicy.maxWeeks
            @MainActor func record(_ date: Date) throws -> Bool {
                let period = try ReportPeriod(unit: .week, focus: date, now: date)
                let items = [task(date)]
                return try archive.record(period: period, verify: {}) {
                    try WeekBaseline.capture(items: items, preferences: .init(), catalog: nil, period: period)
                }
            }
            for index in .zero...count {
                let day = try #require(WeekPolicy.shift(first, by: index))
                let saved = try record(day)
                #expect(saved)
            }
            let snapshot = try archive.read()
            #expect(snapshot.weeks.count == count)
            #expect(snapshot.weeks.first?.week == WeekPolicy.key(second))
            #expect(snapshot.weeks.last?.capturedAt == WeekPolicy.shift(first, by: count))
            #expect(throws: (any Error).self) { try archive.check(empty) }
            #expect(throws: (any Error).self) { try record(first) }
            try archive.check(snapshot)
        }
    }

    @Test("空目录不留空周，首项排期保存成功后留存，后续新增不改变首版")
    func firstSuccessfulSave() throws {
        try isolated { home, first, _ in
            let store = PlanStore(home: home, weekClock: { first })
            store.captureWeekIfNeeded()
            let path = home.appending(path: WeekBaselinePolicy.file)
            #expect(!FileManager.default.fileExists(atPath: path.path))
            let initial = task(first)
            try store.save(initial, replacing: nil)
            let frozen = try Data(contentsOf: path)
            try store.save(PlanItem(title: Fixture.nextTitle, planned: first), replacing: nil)
            let captured = try baseline(home, for: first)
            #expect(captured.entries.map(\.id) == [initial.reviewIdentity])
            #expect(try Data(contentsOf: path) == frozen)
            #expect(store.weeks.isEmpty)
        }
    }

    @Test("跨周后直接修改下周任务，先留存新周写前排期，旧周仍可核对")
    func firstWriteAcrossWeeks() throws {
        try isolated { home, first, next in
            let clock = Clock(first)
            let store = PlanStore(home: home, weekClock: { clock.now })
            let initial = task(first), upcoming = task(next)
            try store.save(initial, replacing: nil)
            try store.save(upcoming, replacing: nil)
            let saved = try #require(store.items.first { $0.id == upcoming.id })
            var moved = saved
            let later = try #require(WeekPolicy.shift(next, by: WeekPolicy.next))
            moved.planned = later
            moved.estimatedMinutes = Fixture.revised
            clock.now = next
            try store.save(moved, replacing: saved, reason: Fixture.reason)
            let original = try baseline(home, for: first)
            let current = try baseline(home, for: next)
            #expect(original.entries.map(\.id) == [initial.reviewIdentity])
            #expect(current.capturedAt == next)
            #expect(current.entries.map(\.id) == [upcoming.reviewIdentity])
            #expect(current.entries.first?.estimate == Fixture.estimate)
            let disk = PlanStore(home: home)
            #expect(disk.items.first { $0.id == upcoming.id }?.planned == moved.planned)
        }
    }

    @Test("旧实例跨周后不得抢占新周，重新加载后按已提交版本留存")
    func staleReaderCannotClaimWeek() throws {
        try isolated { home, first, next in
            let clock = Clock(first)
            let old = PlanStore(home: home, weekClock: { clock.now })
            try old.save(task(first), replacing: nil)
            try old.save(task(next), replacing: nil)
            let other = PlanStore(home: home)
            let saved = try #require(other.items.first { $0.planned == next })
            var changed = saved
            changed.estimatedMinutes = Fixture.revised
            try other.save(changed, replacing: saved)
            clock.now = next
            old.captureWeekIfNeeded()
            #expect(throws: Problem.self) {
                try old.save(PlanItem(title: Fixture.nextTitle, planned: next), replacing: nil)
            }
            let weeks = try WeekBaselineArchive(home: home).read().weeks
            #expect(!weeks.contains { $0.week == WeekPolicy.key(next) })
            old.reload()
            let result = try baseline(home, for: next)
            #expect(result.entries.map(\.id) == [saved.reviewIdentity])
            #expect(result.entries.first?.estimate == Fixture.revised)
        }
    }

    @Test("历史集合可以为空，已留存的周缺少所有排期时保留原文件")
    func invalidEmptyWeek() throws {
        try isolated { home, first, _ in
            let archive = WeekBaselineArchive(home: home)
            try WeekBaselineArchive.History().validate()
            let period = try ReportPeriod(unit: .week, focus: first, now: first)
            let empty = try WeekBaseline.capture(items: [], preferences: .init(), catalog: nil, period: period)
            let bytes = try JSONEncoder().encode(WeekBaselineArchive.History(weeks: [empty]))
            let path = home.appending(path: WeekBaselinePolicy.file)
            try bytes.write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: Fixture.privateMode], ofItemAtPath: path.path)
            #expect(throws: (any Error).self) { try archive.read() }
            let store = PlanStore(home: home, weekClock: { first })
            let item = task(first)
            try store.save(item, replacing: nil)
            #expect(store.issue == nil && store.items.map(\.id) == [item.id])
            #expect(try Data(contentsOf: path) == bytes)
        }
    }

    @Test("计划文件字节相同也不能借用另一资料目录的锁来写入原计划")
    func lockIdentity() throws {
        try isolated { home, first, _ in
            let other = try CompleteAwaitTests.home()
            defer { try? FileManager.default.removeItem(at: other) }
            let item = task(first)
            let period = try ReportPeriod(unit: .week, focus: first, now: first)
            let entry = try WeekBaseline.capture(items: [item], preferences: .init(), catalog: nil, period: period)
            let locked = try LocalArchiveFile<PlanArchivePolicy>(home: home)
            let otherArchive = WeekBaselineArchive(home: other)
            try locked.exclusively {
                #expect(throws: (any Error).self) {
                    try otherArchive.record(period: period, lockedPlan: locked, verify: {}) { entry }
                }
                let matched = try WeekBaselineArchive(home: home).record(
                    period: period, lockedPlan: locked, verify: {}) { entry }
                #expect(matched)
            }
            #expect(try otherArchive.read().isEmpty)
            #expect(try baseline(home, for: first) == entry)
        }
    }

    @Test("损坏的独立归档不能覆盖，计划仍正常保存和重载")
    func damagedArchiveDoesNotBlockPlanning() throws {
        try isolated { home, first, _ in
            let path = home.appending(path: WeekBaselinePolicy.file)
            try Fixture.damaged.write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: Fixture.privateMode], ofItemAtPath: path.path)
            let store = PlanStore(home: home, weekClock: { first })
            let item = task(first)
            try store.save(item, replacing: nil)
            let disk = PlanStore(home: home, weekClock: { first })
            #expect(disk.issue == nil && disk.items.map(\.id) == [item.id])
            #expect(throws: (any Error).self) { try WeekBaselineArchive(home: home).read() }
            #expect(try Data(contentsOf: path) == Fixture.damaged)
        }
    }

    @Test("指向有效基线的符号链接仍须拒绝，不能替换链接或改动目标")
    func symbolicLinkRemainsUntouched() throws {
        try isolated { home, first, next in
            let files = FileManager.default
            let seed = PlanStore(home: home, weekClock: { first })
            try seed.save(task(first), replacing: nil)
            try seed.save(task(next), replacing: nil)
            let path = home.appending(path: WeekBaselinePolicy.file)
            let target = home.appending(path: Fixture.target)
            try files.moveItem(at: path, to: target)
            let original = try Data(contentsOf: target)
            try files.createSymbolicLink(at: path, withDestinationURL: target)
            #expect(throws: (any Error).self) { try WeekBaselineArchive(home: home).read() }
            let store = PlanStore(home: home, weekClock: { next })
            store.captureWeekIfNeeded()
            try store.save(PlanItem(title: Fixture.nextTitle, planned: next), replacing: nil)
            #expect(try files.destinationOfSymbolicLink(atPath: path.path) == target.path)
            #expect(try Data(contentsOf: target) == original)
        }
    }

    @Test("清除 OmniFocus 副本时只移除外部基线条目，保留本地任务与原估时")
    func remoteCleanupKeepsLocalHistory() throws {
        try isolated { home, first, _ in
            let seed = PlanStore(home: home)
            let local = task(first)
            try seed.save(local, replacing: nil)
            let row = OmniPlanRecord(id: Fixture.remoteID, title: Fixture.remoteTitle, project: nil,
                                     tags: [], planned: first, due: nil, completed: nil, status: .open)
            let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [row.id], parents: [:],
                                      tags: [], plannedDates: [row.id: first], displayOnly: [])
            try seed.mergeSnapshot(OmniSnapshot(items: [row], catalog: catalog), links: [], at: first)
            let store = PlanStore(home: home, weekClock: { first })
            let before = try baseline(home, for: first)
            #expect(before.entries.contains { $0.origin == .omniFocus })
            #expect(try store.clearRemote())
            let after = try baseline(home, for: first)
            #expect(after.entries.map(\.id) == [local.reviewIdentity])
            #expect(after.entries.first?.estimate == Fixture.estimate)
            #expect(after.capturedAt == before.capturedAt)
        }
    }
}
