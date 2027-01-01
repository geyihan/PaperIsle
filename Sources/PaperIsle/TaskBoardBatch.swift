import Foundation
import IsleCore

/// Validation rules shared by toolbar, keyboard and future bulk actions.
enum TaskBoardBatchPolicy {
    static let emptySelection = Problem("请先选择至少一个任务。")
    static let duplicateSelection = Problem("选择中包含重复任务，请重新选择。")
    static let staleSelection = TaskBoardPolicy.stale
    static let completedSelection = Problem("已完成任务不能参加看板批量操作。")
    static let restrictedSelection = Problem("历史任务、已完成项目任务和外部任务不能参加此批量操作。")
    static let capacity = Problem("目标列已达在制上限，请先移出任务或调整列设置。")
}

/// A validated, deterministic description of one board bulk action.
/// It contains identifiers and the destination only. It never writes plans or
/// invokes OmniFocus, so callers can perform their own fresh revision checks.
struct TaskBoardBatchPlan: Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case move
        case complete
    }

    let kind: Kind
    let ids: [UUID]
    let source: [UUID: TaskBoardLane]
    let destination: TaskBoardLane?
    let targetStatus: PlanStatus?

    private init(kind: Kind, ids: [UUID], source: [UUID: TaskBoardLane],
                 destination: TaskBoardLane? = nil, targetStatus: PlanStatus? = nil) {
        self.kind = kind
        self.ids = ids
        self.source = source
        self.destination = destination
        self.targetStatus = targetStatus
    }

    static func move(_ ids: [UUID], to destination: TaskBoardLane,
                     projection: TaskBoardProjection, scope: TaskBoardScope? = nil) throws -> Self {
        let selection = try validated(ids, projection: projection, allowDone: false)
        if let scope {
            guard selection.ids.allSatisfy({ id in
                guard let card = scope.cards[id] else { return false }
                return !card.isHistorical && !card.closedProject
            }) else { throw TaskBoardBatchPolicy.restrictedSelection }
        }
        guard let lane = projection.lanes.first(where: { $0.id == destination }) else {
            throw TaskBoardBatchPolicy.staleSelection
        }
        let incoming = selection.ids.count { selection.source[$0] != destination }
        // Lowering a limit can leave the lane over capacity. Reordering
        // existing cards never claims another place.
        if incoming > .zero, let limit = lane.column.limit, lane.all.count + incoming > limit {
            throw TaskBoardBatchPolicy.capacity
        }
        return Self(kind: .move, ids: selection.ids, source: selection.source,
                    destination: destination)
    }

    static func complete(_ ids: [UUID], projection: TaskBoardProjection,
                         scope: TaskBoardScope) throws -> Self {
        let selection = try validated(ids, projection: projection, allowDone: false)
        guard selection.ids.allSatisfy({ id in
            guard let card = scope.cards[id] else { return false }
            return !card.finished && !card.isHistorical && !card.closedProject && card.item.origin == .local
        }) else {
            throw TaskBoardBatchPolicy.restrictedSelection
        }
        return Self(kind: .complete, ids: selection.ids, source: selection.source,
                    targetStatus: .done)
    }

    private static func validated(_ ids: [UUID], projection: TaskBoardProjection,
                                  allowDone: Bool) throws -> (ids: [UUID], source: [UUID: TaskBoardLane]) {
        guard !ids.isEmpty else { throw TaskBoardBatchPolicy.emptySelection }
        let selected = Set(ids)
        guard selected.count == ids.count else { throw TaskBoardBatchPolicy.duplicateSelection }
        guard ids.allSatisfy(projection.displayed.contains) else { throw TaskBoardBatchPolicy.staleSelection }
        guard allowDone || selected.isDisjoint(with: projection.done) else {
            throw TaskBoardBatchPolicy.completedSelection
        }
        var source = [UUID: TaskBoardLane]()
        for id in ids {
            guard let lane = projection.location[id] else { throw TaskBoardBatchPolicy.staleSelection }
            source[id] = lane
        }
        let order = projection.lanes.flatMap { $0.outline.cardIDs(collapsed: []) }
        let ordered = order.filter(selected.contains)
        guard ordered.count == selected.count, Set(ordered) == selected else {
            throw TaskBoardBatchPolicy.staleSelection
        }
        return (ordered, source)
    }
}

private extension Array where Element == UUID {
    func count(where predicate: (UUID) -> Bool) -> Int {
        reduce(into: 0) { count, id in if predicate(id) { count += 1 } }
    }
}
