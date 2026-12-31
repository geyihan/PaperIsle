import Foundation
import Testing
@testable import PaperIsle

struct TaskBoardKeyboardTests {
    private func id(_ value: String) -> UUID { UUID(uuidString: value)! }
    private var a: UUID { id("00000000-0000-0000-0000-000000000001") }
    private var b: UUID { id("00000000-0000-0000-0000-000000000002") }
    private var c: UUID { id("00000000-0000-0000-0000-000000000003") }
    private var d: UUID { id("00000000-0000-0000-0000-000000000004") }
    private var e: UUID { id("00000000-0000-0000-0000-000000000005") }

    private func layout() throws -> TaskBoardKeyboardLayout {
        try .init(lanes: [
            .init(id: .lane(.queue), cards: [a, b]),
            .init(id: .lane(.doing), cards: []),
            .init(id: .lane(.review), cards: [c]),
            .init(id: .lane(.waiting), cards: [d, e]),
            .init(id: .completed, cards: [])
        ])
    }

    @Test func validatesDuplicateLanesAndCards() {
        #expect(throws: TaskBoardKeyboardError.duplicateLane(.lane(.queue))) {
            try TaskBoardKeyboardLayout(lanes: [
                .init(id: .lane(.queue), cards: [a]),
                .init(id: .lane(.queue), cards: [b])
            ])
        }
        #expect(throws: TaskBoardKeyboardError.duplicateCard(a)) {
            try TaskBoardKeyboardLayout(lanes: [
                .init(id: .lane(.queue), cards: [a]),
                .init(id: .lane(.doing), cards: [a])
            ])
        }
    }

    @Test func verticalNavigationClampsAtLaneEdges() throws {
        let board = try layout()
        #expect(try board.move(a, direction: .up) == a)
        #expect(try board.move(a, direction: .down) == b)
        #expect(try board.move(b, direction: .down) == b)
        #expect(try board.move(b, direction: .home) == a)
        #expect(try board.move(a, direction: .end) == b)
    }

    @Test func horizontalNavigationSkipsEmptyLanesAndClampsRow() throws {
        let board = try layout()
        #expect(try board.move(a, direction: .right) == c)
        #expect(try board.move(b, direction: .right) == c)
        #expect(try board.move(c, direction: .left) == a)
        #expect(try board.move(c, direction: .right) == d)
        #expect(try board.move(d, direction: .left) == c)
        #expect(try board.move(a, direction: .left) == a)
        #expect(try board.move(e, direction: .right) == e)
    }

    @Test func cursorMovementReplacesOrExtendsSelection() throws {
        let board = try layout()
        let initial = try board.cursor(anchor: a, focus: a)
        let moved = try board.moved(initial, direction: .down)
        #expect(moved.anchor == b && moved.focus == b && moved.selected == [b])
        let extended = try board.moved(initial, direction: .down, extending: true)
        #expect(extended.anchor == a && extended.focus == b && extended.selected == [a, b])
        let across = try board.moved(initial, direction: .right, extending: true)
        #expect(across.selected == [a, b, c])
    }

    @Test func unknownCardsAreRejected() throws {
        let board = try layout()
        let unknown = id("00000000-0000-0000-0000-000000000099")
        #expect(throws: TaskBoardKeyboardError.unknownCard(unknown)) {
            try board.move(unknown, direction: .down)
        }
        #expect(throws: TaskBoardKeyboardError.unknownCard(unknown)) {
            try board.cursor(anchor: a, focus: a, selected: [unknown])
        }
        #expect(throws: TaskBoardKeyboardError.unknownCard(unknown)) {
            try board.range(from: a, to: unknown)
        }
    }

    @Test func firstAndLastCardIgnoreEmptyLanes() throws {
        let board = try layout()
        #expect(board.firstCard() == a)
        #expect(board.lastCard() == e)
        #expect(board.cards == [a, b, c, d, e])
    }

    @MainActor @Test func projectionInitializerPreservesVisibleLaneOrder() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let queue = PlanItem(title: "队列")
        let done = PlanItem(title: "完成", status: .done, completed: .now)
        try store.save(queue, replacing: nil)
        try store.save(done, replacing: nil)
        let scope = try TaskBoardScope(items: store.items, catalog: nil, version: store.generation,
                                       enabled: false, now: .now)
        let projection = try TaskBoardProjection(scope: scope, state: .init())
        let board = try TaskBoardKeyboardLayout(projection: projection)
        #expect(board.cards == [queue.id, done.id])
        #expect(try board.position(of: queue.id).lane == .lane(.queue))
        #expect(try board.position(of: done.id).lane == .completed)
    }
}
