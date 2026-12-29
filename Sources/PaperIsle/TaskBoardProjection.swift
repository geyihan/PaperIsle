import Foundation
import IsleCore
import OSLog

struct TaskBoardProjection: Sendable {
    struct Lane: Identifiable, Sendable {
        let column: TaskBoardState.Column
        var id: TaskBoardLane { column.id }
        let all: [UUID]
        let shown: [UUID]
        var full: Bool { column.limit.map { all.count >= $0 } ?? false }
    }

    let lanes: [Lane]
    let done: [UUID]
    let location: [UUID:TaskBoardLane]
    // Only visible manual positions can be released. A pin remains a pin
    // when its current column happens to match the inferred status.
    let automaticTargets: [UUID: TaskBoardLane]
    let displayed: Set<UUID>
    let summary: TaskBoardPeriod.Summary
    let metrics: [UUID: TaskBoardPeriod.Metrics]
    var onlyFinished: Bool { !done.isEmpty && done.count == displayed.count }
    let ordinal: [UUID:Int]
    private let retained: Set<UUID>
    private let externalVersion: UUID?
    let query: String
    private let state: TaskBoardState

    private static func inferred(_ card: TaskBoardScope.Card) -> TaskBoardLane {
        if card.action == .waiting { return .waiting }
        return card.execution == .doing ? .doing : .queue
    }

    init(scope: TaskBoardScope, state: TaskBoardState, query: String = "", period: TaskBoardPeriod? = nil) throws {
        try Task.checkCancellation()
        try state.validate()
        try period?.validate()
        try PlanPolicy.checkInput(query, "看板搜索", limit: PlanPolicy.maxTitle)
        let text = query.clean
        func matches(_ item: PlanItem, parent: String?) -> Bool {
            text.isEmpty || [item.title, parent, item.project?.fullName].contains {
                $0?.localizedCaseInsensitiveContains(text) == true
            }
        }
        var shown = Set<UUID>(), completed = [UUID]()
        var summary = TaskBoardPeriod.Summary(), metrics = [UUID: TaskBoardPeriod.Metrics]()
        var placement = [UUID:TaskBoardLane]()
        var grouped = [TaskBoardLane:[UUID]]()
        var pinned = [UUID: TaskBoardLane]()
        var targets = [UUID: TaskBoardLane]()
        // Explicit positions come first, including a manual return to queue.
        // A reopened execution regains its position, a new occurrence does not.
        for column in state.columns {
            try Task.checkCancellation()
            let automatic = Set(column.followsStatus ?? [])
            for id in column.positions {
                guard let card = scope.cards[id], !card.finished else { continue }
                let inferred = Self.inferred(card)
                let isAutomatic = automatic.contains(id)
                guard !isAutomatic || inferred == column.id else { continue }
                if !isAutomatic { pinned[id] = inferred }
                placement[id] = column.id
                grouped[column.id, default: []].append(id)
            }
        }
        for id in scope.order {
            try Task.checkCancellation()
            guard let card = scope.cards[id] else { throw TaskBoardPolicy.stale }
            if !card.finished && placement[id] == nil {
                let lane = Self.inferred(card)
                placement[id] = lane
                grouped[lane, default: []].append(id)
            }
            guard scope.visible.contains(id), matches(card.item, parent: card.parent) else { continue }
            // Date and subset restrict only this view. A completion belongs
            // to one date, while its work can contribute to earlier periods.
            if let period {
                let value = period.metrics(for: card, now: scope.now)
                summary.include(card, metrics: value, lane: placement[id])
                guard value.matches(period.subset, lane: placement[id]) else { continue }
                metrics[id] = value
            }
            guard shown.insert(id).inserted else { throw PlanArchivePolicy.invalidSync }
            if card.finished { completed.append(id) }
            else if let target = pinned[id] { targets[id] = target }
        }
        if let period {
            for group in scope.loggedParents {
                try Task.checkCancellation()
                guard matches(group.item, parent: group.parent) else { continue }
                summary.includeParent(group.item, seconds: period.actualSeconds(for: group.item, now: scope.now))
            }
            completed.sort {
                (scope.cards[$0]?.item.completed ?? .distantPast) > (scope.cards[$1]?.item.completed ?? .distantPast)
            }
            PlanArchivePolicy.log.debug("Board projected, unit=\(period.unit.rawValue), subset=\(period.subset.rawValue), cards=\(shown.count), done=\(completed.count)")
        }
        lanes = state.columns.map { column in
            let all = grouped[column.id] ?? []
            return Lane(column: column, all: all, shown: all.filter(shown.contains))
        }
        var ordinal = [UUID:Int]()
        for lane in lanes {
            for (index, id) in lane.shown.enumerated() { ordinal[id] = index }
        }
        self.ordinal = ordinal
        retained = scope.retained
        externalVersion = scope.enabled ? scope.version : nil
        done = completed
        location = placement
        automaticTargets = targets
        displayed = shown
        self.summary = summary
        self.metrics = metrics
        self.query = query
        self.state = state
    }

    func checkBinding(_ id: UUID, lane: TaskBoardLane, snapshot: TaskBoardArchive.Snapshot, version: UUID) throws {
        guard externalVersion == version, state == snapshot.state, displayed.contains(id), location[id] == lane
        else { throw TaskBoardPolicy.stale }
    }

    func moving(_ id: UUID, to lane: TaskBoardLane, before anchor: UUID?) throws -> TaskBoardState {
        let target = try destination(for: id, lane: lane)
        guard anchor != id, anchor.map(target.shown.contains) ?? true,
              let index = state.columns.firstIndex(where: { $0.id == lane }) else { throw TaskBoardPolicy.stale }
        var ordered = target.all.filter { $0 != id }
        let offset = anchor.flatMap { ordered.firstIndex(of: $0) } ?? ordered.endIndex
        ordered.insert(id, at: offset)
        guard ordered != target.all else { return state }

        // Pin only the dragged execution on a cross-column move. An implicit
        // neighbour may have changed status since its last saved sort order.
        let members = Set(ordered)
        var pinned = Set<UUID>()
        var result = state
        for i in result.columns.indices {
            let original = state.columns[i]
            pinned.formUnion(Set(original.positions).subtracting(original.followsStatus ?? []))
            if i != index {
                result.columns[i].positions.removeAll(where: members.contains)
                result.columns[i].followsStatus?.removeAll(where: members.contains)
            }
        }
        if location[id] != lane { pinned.insert(id) }
        var positions = target.column.positions.filter { $0 != id }
        let existing = Set(positions)
        positions.append(contentsOf: target.all.filter { $0 != id && !existing.contains($0) })
        let insertion = anchor.flatMap { positions.firstIndex(of: $0) } ?? positions.endIndex
        positions.insert(id, at: insertion)
        result.columns[index].positions = positions
        result.columns[index].followsStatus = positions.filter { !pinned.contains($0) }
        result = result.retaining(retained)
        try result.validate()
        return result
    }

    func restoringAutomatic(_ id: UUID) throws -> TaskBoardState {
        guard let lane = automaticTargets[id] else { throw TaskBoardPolicy.stale }
        _ = try destination(for: id, lane: lane)
        guard let from = location[id],
              let index = state.columns.firstIndex(where: { $0.id == from }) else { throw TaskBoardPolicy.stale }
        var result = state
        if from == lane {
            // Keep the user's sort order while following future changes.
            var automatic = result.columns[index].followsStatus ?? []
            automatic.append(id)
            result.columns[index].followsStatus = automatic
        } else {
            result.columns[index].positions.removeAll { $0 == id }
        }
        try result.validate()
        PlanArchivePolicy.log.debug("Automatic board placement prepared, changed lane=\(from != lane, privacy: .public)")
        return result
    }

    func destination(for id: UUID, lane: TaskBoardLane) throws -> Lane {
        guard displayed.contains(id), let from = location[id],
              let target = lanes.first(where: { $0.id == lane }) else { throw TaskBoardPolicy.stale }
        guard from == lane || !target.full else {
            throw Problem("目标列已达在制上限，请先移出任务或调整列设置。")
        }
        return target
    }
}
