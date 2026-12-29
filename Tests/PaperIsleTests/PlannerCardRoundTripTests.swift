import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("看板与四象限写入隔离")
struct PlannerCardRoundTripTests {
    private enum Fixture {
        static let title = "整理学习记录", day = "2026-12-28"
        static let estimate = PlanClock.minutesPerHour, block = PlanCapacitySettings.defaultBlock
        static let clock = PlanCapacitySettings().workdayStart
        static let one = 1
    }

    @Test("跨列、换标、重新打开和双向撤销保持一个分段任务，累计和本期工时均不变")
    func linkAndUndo() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let directory = try PlanQuadrantDirectory(items: [], preferences: store.preferences, catalog: nil, filter: .init())
        let config = directory.defaults
        try store.updateQuadrantConfig(config, directory: directory, version: store.generation)
        let label = try directory.checked(try #require(config.tagIDs[.q1]))
        let day = try WeekPolicy.decode(Fixture.day)
        let period = TaskBoardPeriod(unit: .week, focus: day)
        let tomorrow = TaskBoardPeriod(focus: day).interval.end
        let first = PlanSchedulePart(day: day, clock: Fixture.clock, minutes: Fixture.block)
        let second = PlanSchedulePart(day: tomorrow, clock: Fixture.clock, minutes: Fixture.block, schedulePinned: true)
        var task = PlanItem(title: Fixture.title, tags: [label], estimatedMinutes: Fixture.estimate)
        try task.setScheduleParts([first, second])
        try store.save(task, replacing: nil)
        let persisted = try #require(store.items.first { $0.id == task.id })
        let worked = try first.interval()
        let saved = try store.recordWork(.init(kind: .manual, spans: [.init(start: worked.start, end: worked.end)]),
                                         for: persisted, version: store.generation)
        let archive = TaskBoardArchive(home: home)
        func projection(_ current: PlanStore) throws -> TaskBoardProjection {
            let scope = try TaskBoardScope(items: current.items, catalog: nil, version: current.generation,
                                            enabled: false, preferences: current.preferences, now: worked.end)
            return try TaskBoardProjection(scope: scope, state: archive.read().state, period: period)
        }
        let original = try archive.read()
        let initial = try projection(store)
        let id = saved.reviewIdentity
        #expect(initial.location[id] == .doing)
        let moved = try initial.moving(id, to: .review, before: nil)
        let snapshot = try archive.save(moved, replacing: original, store: store, version: store.generation)
        #expect(store.items == [saved])
        let live = try PlanQuadrantDirectory(items: store.items, preferences: store.preferences, catalog: nil, filter: .init())
        let change = try PlanQuadrantMove(item: saved, version: store.generation, config: config,
                                          directory: live, target: .q2, milestone: nil)
        let undo = try change.applyLocal(in: store, enabled: false)
        let reopened = PlanStore(home: home)
        let updated = try #require(reopened.items.first)
        #expect(config.classify(updated.tags).quadrant == .q2)
        #expect(updated.workLog == saved.workLog && updated.scheduleParts == saved.scheduleParts)
        let linked = try projection(reopened)
        #expect(linked.location[id] == .review && linked.automaticTargets[id] == .doing)
        #expect(linked.summary.total == Fixture.one && linked.summary.actualSeconds == saved.actualSeconds)
        #expect(linked.metrics[id]?.partCount == saved.scheduleParts?.count)
        #expect(throws: (any Error).self) { try change.applyLocal(in: store, enabled: false) }
        let automatic = try linked.restoringAutomatic(id)
        _ = try archive.save(automatic, replacing: snapshot, store: store, version: store.generation)
        #expect(store.items == [updated])
        try undo.restore(in: store)
        #expect(store.items == [saved])
        #expect(try projection(store).location[id] == .doing)
    }
}
