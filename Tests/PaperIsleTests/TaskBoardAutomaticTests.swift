import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct TaskBoardAutomaticTests {
    private typealias F = ActionFixture
    private let now = F.now
    private enum Sample {
        static let item = "练习章节", kept = "校订", other = "读书", active = "分析"
        static let first = "第一课", second = "第二课", visible = "可见"
        static let hiddenDoing = "整理资料", hiddenPinned = "周计划"
        static let auto = "自动归列", neighbour = "同列任务"
        static let series = "exercise", occurrence = "exercise.1"
    }

    private func index(_ lane: TaskBoardLane, in board: TaskBoardState) throws -> Int {
        try #require(board.columns.firstIndex { $0.id == lane })
    }

    @Test func restoresCrossColumnPinWithoutTouchingOtherEntries() throws {
        let item = PlanItem(title: Sample.item, status: .doing)
        let kept = PlanItem(title: Sample.kept)
        let other = PlanItem(title: Sample.other)
        let active = PlanItem(title: Sample.active, status: .doing)
        let staleID = UUID()

        var state = TaskBoardState()
        let queue = try index(.queue, in: state)
        let doing = try index(.doing, in: state)
        let waiting = try index(.waiting, in: state)
        let review = try index(.review, in: state)
        state.columns[waiting].positions = [staleID]
        state.columns[review].limit = [item, kept].count
        state.columns[review].positions = [item.id, kept.id]

        let scope = try TaskBoardScope(items: [item, kept, other, active], catalog: nil,
                                       version: UUID(), enabled: false, now: now)
        let view = try TaskBoardProjection(scope: scope, state: state)
        #expect(view.location[item.id] == .review)
        #expect(view.automaticTargets == [item.id: .doing, kept.id: .queue])

        let restored = try view.restoringAutomatic(item.id)
        try restored.validate()
        #expect(restored.columns[queue] == state.columns[queue])
        #expect(restored.columns[doing] == state.columns[doing])
        #expect(restored.columns[waiting].positions == [staleID])
        #expect(restored.columns[review].positions == [kept.id])
        #expect(restored.columns[review].limit == state.columns[review].limit)
        #expect(restored.columns[review].followsStatus == nil)

        let projected = try TaskBoardProjection(scope: scope, state: restored)
        #expect(projected.location[item.id] == .doing)
        #expect(projected.lanes[doing].all.contains(item.id))
        #expect(projected.lanes[review].all == [kept.id])
        #expect(projected.automaticTargets == [kept.id: .queue])
    }

    @Test func restoresMatchingLanePreservingOrderAndFollowsStatusAtLimit() throws {
        let first = PlanItem(title: Sample.first)
        var second = PlanItem(title: Sample.second)
        var state = TaskBoardState()
        let queue = try index(.queue, in: state)
        let doing = try index(.doing, in: state)
        let waiting = try index(.waiting, in: state)
        let review = try index(.review, in: state)
        state.columns[queue].limit = [first, second].count
        state.columns[queue].positions = [second.id, first.id]
        state.columns[queue].followsStatus = [first.id]

        let scope = try TaskBoardScope(items: [first, second], catalog: nil,
                                       version: UUID(), enabled: false, now: now)
        let view = try TaskBoardProjection(scope: scope, state: state)
        #expect(view.lanes[queue].full)
        #expect(view.lanes[queue].all == [second.id, first.id])
        #expect(view.automaticTargets == [second.id: .queue])

        let restored = try view.restoringAutomatic(second.id)
        try restored.validate()
        #expect(restored.columns[queue].positions == [second.id, first.id])
        #expect(Set(restored.columns[queue].followsStatus ?? []) == [first.id, second.id])
        #expect(restored.columns[queue].followsStatus?.count == state.columns[queue].positions.count)
        #expect(restored.columns[queue].limit == state.columns[queue].limit)
        #expect(restored.columns[doing] == state.columns[doing])
        #expect(restored.columns[waiting] == state.columns[waiting])
        #expect(restored.columns[review] == state.columns[review])

        let same = try TaskBoardProjection(scope: scope, state: restored)
        #expect(same.lanes[queue].all == [second.id, first.id])
        #expect(same.automaticTargets.isEmpty)

        second.status = .doing
        let later = try TaskBoardScope(items: [first, second], catalog: nil,
                                       version: UUID(), enabled: false, now: now)
        let moved = try TaskBoardProjection(scope: later, state: restored)
        #expect(moved.location[first.id] == .queue)
        #expect(moved.location[second.id] == .doing)
        #expect(moved.automaticTargets.isEmpty)

        var legacy = state
        legacy.columns[queue].followsStatus = nil
        let legacyView = try TaskBoardProjection(scope: scope, state: legacy)
        #expect(legacyView.automaticTargets == [second.id: .queue, first.id: .queue])
        let legacyRestored = try legacyView.restoringAutomatic(second.id)
        #expect(legacyRestored.columns[queue].positions == [second.id, first.id])
        #expect(legacyRestored.columns[queue].followsStatus == [second.id])
    }

    @Test func rejectsRestoreWhenHiddenOccupantsSaturateTargetAndExcludesHiddenPins() throws {
        let item = PlanItem(title: Sample.visible, status: .doing)
        let hiddenOccupant = PlanItem(title: Sample.hiddenDoing, status: .doing)
        let hiddenPinned = PlanItem(title: Sample.hiddenPinned)
        var state = TaskBoardState()
        let doing = try index(.doing, in: state)
        let waiting = try index(.waiting, in: state)
        let review = try index(.review, in: state)
        state.columns[doing].limit = TaskBoardPolicy.capacity.lowerBound
        state.columns[waiting].positions = [hiddenPinned.id]
        state.columns[review].positions = [item.id]

        let scope = try TaskBoardScope(items: [item, hiddenOccupant, hiddenPinned], catalog: nil,
                                       version: UUID(), enabled: false, now: now)
        let view = try TaskBoardProjection(scope: scope, state: state, query: Sample.visible)
        #expect(view.displayed == [item.id])
        #expect(view.lanes[doing].shown.isEmpty)
        #expect(view.lanes[doing].all == [hiddenOccupant.id])
        #expect(view.lanes[doing].full)
        #expect(view.automaticTargets == [item.id: .doing])
        #expect(throws: Problem.self) { try view.restoringAutomatic(item.id) }
        #expect(throws: Problem.self) { try view.restoringAutomatic(hiddenPinned.id) }
    }

    @Test func rejectsNonManualAndStaleIDs() throws {
        let unpinned = PlanItem(title: Sample.auto)
        let neighbour = PlanItem(title: Sample.neighbour)
        let staleID = UUID()
        let unknownID = UUID()
        var state = TaskBoardState()
        let queue = try index(.queue, in: state)
        let review = try index(.review, in: state)
        state.columns[queue].positions = [neighbour.id]
        state.columns[queue].followsStatus = [neighbour.id]
        state.columns[review].positions = [staleID]

        let scope = try TaskBoardScope(items: [unpinned, neighbour], catalog: nil,
                                       version: UUID(), enabled: false, now: now)
        let view = try TaskBoardProjection(scope: scope, state: state)
        #expect(view.automaticTargets.isEmpty)
        #expect(throws: Problem.self) { try view.restoringAutomatic(unpinned.id) }
        #expect(throws: Problem.self) { try view.restoringAutomatic(neighbour.id) }
        #expect(throws: Problem.self) { try view.restoringAutomatic(staleID) }
        #expect(throws: Problem.self) { try view.restoringAutomatic(unknownID) }
    }

    @Test("重复任务只解锁当前执行，完成历史保持原位置且不允许解锁")
    func occurrenceIsolation() throws {
        var current = F.item(Sample.series)
        current.reviewID = UUID()
        var past = F.item(Sample.occurrence)
        past.reviewID = current.id
        past.status = .done
        past.completed = now
        let items = [current, past]
        var catalog = F.catalog(items)
        catalog.completionStates?[Sample.series] = .init(repeating: true, past: false, modified: nil)
        catalog.completionStates?[Sample.occurrence] = .init(repeating: false, past: true, modified: nil)
        let scope = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true,
                                       now: now, includeCompletedHistory: true)
        var state = TaskBoardState()
        let review = try index(.review, in: state)
        state.columns[review].positions = items.map(\.reviewIdentity)
        let view = try TaskBoardProjection(scope: scope, state: state)
        #expect(view.done == [past.reviewIdentity])
        #expect(view.automaticTargets == [current.reviewIdentity: .queue])
        #expect(throws: Problem.self) { try view.restoringAutomatic(past.reviewIdentity) }
        let restored = try view.restoringAutomatic(current.reviewIdentity)
        #expect(restored.columns[review].positions == [past.reviewIdentity])
    }

    @MainActor @Test("恢复自动后可撤销，计划数据和版本均不变化")
    func undoRelease() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let task = PlanItem(title: Sample.item)
        try store.save(task, replacing: nil)
        let version = store.generation
        let scope = try TaskBoardScope(items: store.items, catalog: nil, version: version, enabled: false, now: now)
        let archive = TaskBoardArchive(home: home)
        let start = try archive.read()
        let initial = try TaskBoardProjection(scope: scope, state: start.state)
        let pin = try initial.moving(task.reviewIdentity, to: .review, before: nil)
        let saved = try archive.save(pin, replacing: start, store: store, version: version)
        let pinned = try TaskBoardProjection(scope: scope, state: saved.state)
        let release = try pinned.restoringAutomatic(task.reviewIdentity)
        let after = try archive.save(release, replacing: saved, store: store, version: version)
        let undo = TaskBoardUndo(instance: task.reviewIdentity, version: version, enabled: false,
                                 before: saved.state, after: after.state)
        let automatic = try TaskBoardProjection(scope: scope, state: after.state)
        #expect(automatic.location[task.reviewIdentity] == .queue && automatic.automaticTargets.isEmpty)
        let previous = try undo.restoring(after.state, scope: scope, projection: automatic)
        let restored = try archive.save(previous, replacing: after, store: store, version: version)
        #expect(restored.state.columns == saved.state.columns)
        #expect(throws: Problem.self) { try undo.restoring(restored.state, scope: scope, projection: automatic) }
        #expect(store.generation == version && store.items == [task])
    }
}
