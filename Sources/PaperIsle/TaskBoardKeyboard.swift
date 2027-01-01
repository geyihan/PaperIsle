import Foundation

/// A stable identifier for one visible task-board lane. Completed history has a
/// separate identity because `nil` can otherwise be confused with missing data.
enum TaskBoardKeyboardLaneID: Hashable, Sendable {
    case lane(TaskBoardLane)
    case completed
}

struct TaskBoardKeyboardLane: Equatable, Sendable {
    let id: TaskBoardKeyboardLaneID
    let cards: [UUID]

    init(id: TaskBoardKeyboardLaneID, cards: [UUID]) {
        self.id = id
        self.cards = cards
    }
}

enum TaskBoardKeyboardDirection: Equatable, Sendable {
    case up, down, left, right, home, end
}

enum TaskBoardKeyboardError: Error, Equatable, Sendable {
    case duplicateLane(TaskBoardKeyboardLaneID)
    case duplicateCard(UUID)
    case unknownCard(UUID)
    case emptySelection
}

struct TaskBoardKeyboardPosition: Equatable, Sendable {
    let lane: TaskBoardKeyboardLaneID
    let row: Int
    let card: UUID
}

struct TaskBoardKeyboardCursor: Equatable, Sendable {
    let anchor: UUID
    let focus: UUID
    let selected: Set<UUID>

    init(anchor: UUID, focus: UUID, selected: Set<UUID>) {
        self.anchor = anchor
        self.focus = focus
        self.selected = selected
    }
}

/// Pure keyboard navigation for the board. It owns the visible order supplied
/// by the projection, so UI focus and batch selection can share one contract.
struct TaskBoardKeyboardLayout: Equatable, Sendable {
    let lanes: [TaskBoardKeyboardLane]
    private let positions: [UUID: TaskBoardKeyboardPosition]
    private let laneIndexes: [TaskBoardKeyboardLaneID: Int]
    private let ordered: [UUID]

    init(lanes: [TaskBoardKeyboardLane]) throws {
        var seenLanes = Set<TaskBoardKeyboardLaneID>()
        var seenCards = Set<UUID>()
        var positions = [UUID: TaskBoardKeyboardPosition]()
        var laneIndexes = [TaskBoardKeyboardLaneID: Int]()
        var ordered = [UUID]()

        for (laneIndex, lane) in lanes.enumerated() {
            guard seenLanes.insert(lane.id).inserted else {
                throw TaskBoardKeyboardError.duplicateLane(lane.id)
            }
            laneIndexes[lane.id] = laneIndex
            for (row, card) in lane.cards.enumerated() {
                guard seenCards.insert(card).inserted else {
                    throw TaskBoardKeyboardError.duplicateCard(card)
                }
                positions[card] = TaskBoardKeyboardPosition(lane: lane.id, row: row, card: card)
                ordered.append(card)
            }
        }

        self.lanes = lanes
        self.positions = positions
        self.laneIndexes = laneIndexes
        self.ordered = ordered
    }

    init(projection: TaskBoardProjection, folds: TaskBoardFolds = .init(), showDone: Bool = true) throws {
        var lanes = projection.lanes.map { lane in
            TaskBoardKeyboardLane(id: .lane(lane.id),
                                  cards: lane.outline.cardIDs(collapsed: folds.collapsed(in: lane.id)))
        }
        if showDone {
            lanes.append(TaskBoardKeyboardLane(id: .completed,
                cards: projection.completedOutline.cardIDs(collapsed: folds.collapsed(in: nil))))
        }
        try self.init(lanes: lanes)
    }

    var cards: [UUID] { ordered }

    func position(of card: UUID) throws -> TaskBoardKeyboardPosition {
        guard let position = positions[card] else {
            throw TaskBoardKeyboardError.unknownCard(card)
        }
        return position
    }

    func contains(_ card: UUID) -> Bool {
        positions[card] != nil
    }

    func firstCard() -> UUID? {
        ordered.first
    }

    func lastCard() -> UUID? {
        ordered.last
    }

    func cursor(anchor: UUID, focus: UUID, selected: Set<UUID> = []) throws -> TaskBoardKeyboardCursor {
        _ = try position(of: anchor)
        _ = try position(of: focus)
        guard selected.allSatisfy({ positions[$0] != nil }) else {
            let unknown = selected.first(where: { positions[$0] == nil })!
            throw TaskBoardKeyboardError.unknownCard(unknown)
        }
        var normalized = selected
        normalized.insert(focus)
        return TaskBoardKeyboardCursor(anchor: anchor, focus: focus, selected: normalized)
    }

    /// Moves focus and returns the resulting selection. Extending a selection
    /// selects the visible ordered range between anchor and focus.
    func moved(_ cursor: TaskBoardKeyboardCursor, direction: TaskBoardKeyboardDirection,
               extending: Bool = false) throws -> TaskBoardKeyboardCursor {
        let target = try move(cursor.focus, direction: direction)
        if !extending {
            return TaskBoardKeyboardCursor(anchor: target, focus: target, selected: [target])
        }
        let range = try range(from: cursor.anchor, to: target)
        return TaskBoardKeyboardCursor(anchor: cursor.anchor, focus: target, selected: range)
    }

    func move(_ card: UUID, direction: TaskBoardKeyboardDirection) throws -> UUID {
        let origin = try position(of: card)
        switch direction {
        case .home:
            return lanes[laneIndexes[origin.lane]!].cards.first ?? card
        case .end:
            return lanes[laneIndexes[origin.lane]!].cards.last ?? card
        case .up:
            return cardAt(lane: origin.lane, row: origin.row - 1) ?? card
        case .down:
            return cardAt(lane: origin.lane, row: origin.row + 1) ?? card
        case .left:
            return try adjacentCard(from: origin, step: -1)
        case .right:
            return try adjacentCard(from: origin, step: 1)
        }
    }

    func range(from first: UUID, to last: UUID) throws -> Set<UUID> {
        let firstIndex = try orderedIndex(of: first)
        let lastIndex = try orderedIndex(of: last)
        let bounds = min(firstIndex, lastIndex)...max(firstIndex, lastIndex)
        return Set(ordered[bounds])
    }

    private func orderedIndex(of card: UUID) throws -> Int {
        guard let index = ordered.firstIndex(of: card) else {
            throw TaskBoardKeyboardError.unknownCard(card)
        }
        return index
    }

    private func cardAt(lane: TaskBoardKeyboardLaneID, row: Int) -> UUID? {
        guard let laneIndex = laneIndexes[lane], row >= .zero,
              row < lanes[laneIndex].cards.count else { return nil }
        return lanes[laneIndex].cards[row]
    }

    private func adjacentCard(from origin: TaskBoardKeyboardPosition, step: Int) throws -> UUID {
        guard let originLaneIndex = laneIndexes[origin.lane] else {
            throw TaskBoardKeyboardError.unknownCard(origin.card)
        }
        var laneIndex = originLaneIndex + step
        while lanes.indices.contains(laneIndex) {
            let lane = lanes[laneIndex]
            if !lane.cards.isEmpty {
                let row = min(origin.row, lane.cards.count - 1)
                return lane.cards[row]
            }
            laneIndex += step
        }
        return origin.card
    }
}

extension TaskBoardOutline {
    /// Keep keyboard traversal and range selection in the actual rendered
    /// order, excluding synthetic parent headers and collapsed descendants.
    func cardIDs(collapsed: Set<UUID>) -> [UUID] {
        visible(collapsed: collapsed).compactMap { $0.title == nil ? $0.id : nil }
    }
}
