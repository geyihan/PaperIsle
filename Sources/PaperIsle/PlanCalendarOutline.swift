import Foundation
import IsleCore

/// A day owns its scheduled rows. An undated OmniFocus action can also be
/// shown as context under its nearest scheduled ancestor, without becoming
/// an assignment, a report row or part of that day's progress.
struct PlanCalendarOutline: Sendable {
    struct Row: Identifiable, Sendable {
        let item: PlanItem
        let depth: Int
        let isContext: Bool
        let schedule: OmniPlanSchedule?
        fileprivate(set) var childCount: Int = .zero
        var id: UUID { item.id }
    }

    let rows: [Row]

    init(flat items: [PlanItem]) {
        rows = items.map { Row(item: $0, depth: .zero, isContext: false, schedule: nil) }
    }

    /// Recover the actual visible parent links after filtering. Sorting the
    /// rows directly would detach children or resurrect hidden ancestors.
    init(sorting outline: Self, by preset: TaskBoardSortPreset, key: (Row) -> TaskBoardSortPreset.Key) throws {
        try Task.checkCancellation()
        let ordered = preset.ordered(outline.rows, key: key)
        guard outline.rows.contains(where: { $0.depth > .zero }) else {
            rows = ordered
            return
        }
        var path = [UUID](), parent = [UUID: UUID]()
        for row in outline.rows {
            try Task.checkCancellation()
            guard row.depth >= .zero, row.depth <= path.count, row.depth < PlanPolicy.maxDepth else {
                throw PlanArchivePolicy.invalidSync
            }
            path.removeLast(path.count - row.depth)
            parent[row.id] = path.last
            path.append(row.id)
        }
        var roots = [Row](), children = [UUID: [Row]]()
        for row in ordered {
            if let id = parent[row.id] { children[id, default: []].append(row) }
            else { roots.append(row) }
        }
        var pending = Array(roots.reversed()), output = [Row]()
        output.reserveCapacity(ordered.count)
        while let row = pending.popLast() {
            try Task.checkCancellation()
            guard output.count < ordered.count else { throw PlanArchivePolicy.invalidSync }
            output.append(row)
            if let branch = children[row.id] { pending.append(contentsOf: branch.reversed()) }
        }
        guard output.count == ordered.count else { throw PlanArchivePolicy.invalidSync }
        rows = output
    }

    /// Keep the nearest visible ancestor through a hidden group, as OmniTaskTree
    /// does for cancelled groups. Context-only rows cannot become assignments.
    init(filtering outline: Self, by include: (PlanItem) -> Bool) throws {
        var output = [Row]()
        var ancestors = [Int?]()
        for row in outline.rows {
            try Task.checkCancellation()
            guard row.depth >= .zero, row.depth <= ancestors.count else { throw PlanArchivePolicy.invalidSync }
            ancestors.removeLast(ancestors.count - row.depth)
            let parent = ancestors.last ?? nil
            guard include(row.item), !row.isContext || parent != nil else {
                ancestors.append(parent)
                continue
            }
            if let parent { output[parent].childCount += 1 }
            let depth = parent.map { output[$0].depth + 1 } ?? .zero
            ancestors.append(output.count)
            output.append(Row(item: row.item, depth: depth, isContext: row.isContext, schedule: row.schedule))
        }
        rows = output
    }

    init(items: [PlanItem], tree: OmniTaskTree, context: Set<UUID>) throws {
        try Task.checkCancellation()
        let scheduled = Set(items.map(\.id))
        guard scheduled.count == items.count, scheduled.isDisjoint(with: context) else {
            throw PlanArchivePolicy.invalidSync
        }
        // Independently sorted children may precede the parent in the calendar.
        // A different day or an excluded ancestor breaks the display chain.
        func nested(_ item: PlanItem) -> Bool {
            var parent = tree.parent(of: item)
            while let current = parent {
                if scheduled.contains(current.id) { return true }
                guard context.contains(current.id) else { break }
                parent = tree.parent(of: current)
            }
            return false
        }
        var output = [Row]()
        var visited = Set<UUID>()
        func append(_ item: PlanItem, depth: Int) throws {
            try Task.checkCancellation()
            let inherited = !scheduled.contains(item.id)
            guard depth < PlanPolicy.maxDepth, visited.insert(item.id).inserted,
                  !inherited || item.planned == nil else { throw PlanArchivePolicy.invalidSync }
            let position = output.count
            output.append(Row(item: item, depth: depth, isContext: inherited, schedule: tree.schedules[item]))
            for child in tree.children(of: item) where scheduled.contains(child.id) || context.contains(child.id) {
                output[position].childCount += 1
                try append(child, depth: depth + 1)
            }
        }
        for item in items {
            try Task.checkCancellation()
            if !nested(item) { try append(item, depth: .zero) }
        }
        guard visited.isSuperset(of: scheduled) else { throw PlanArchivePolicy.invalidSync }
        rows = output
    }

    func visible(collapsed: Set<UUID>) -> [Row] {
        guard !collapsed.isEmpty else { return rows }
        var cutoff = Int.max
        return rows.filter { row in
            guard row.depth <= cutoff else { return false }
            cutoff = collapsed.contains(row.id) ? row.depth : .max
            return true
        }
    }

    /// Return only the newly created task and its displayed ancestors.
    /// The outline is already ordered by depth and excludes hidden tasks.
    func path(to id: UUID) -> Set<UUID> {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return [] }
        var path: Set<UUID> = [id]
        var depth = rows[index].depth
        for row in rows[..<index].reversed() {
            if depth == .zero { break }
            if row.depth < depth {
                path.insert(row.id)
                depth = row.depth
            }
        }
        return path
    }

    /// Collapsing the row itself leaves it actionable, but a highlighted
    /// descendant must stop receiving completion and scheduling commands.
    func hides(_ highlighted: UUID?, collapsing parent: UUID) -> Bool {
        guard let highlighted, highlighted != parent else { return false }
        return path(to: highlighted).contains(parent)
    }

    /// Retain the preview limit and original ordering even if a newly saved
    /// item is beyond the first page. Reserve seats for its ancestor chain.
    func weekPreview(_ visible: [Row], revealing id: UUID?) -> ArraySlice<Row> {
        let limit = PlanCalendarLayout.weekPreview
        let prefix = visible.prefix(limit)
        guard visible.count > limit, let id, !prefix.contains(where: { $0.id == id }),
              visible.dropFirst(limit).contains(where: { $0.id == id }) else { return prefix }
        let branch = path(to: id)
        var remaining = limit - branch.count
        var result = [Row]()
        for row in visible {
            if branch.contains(row.id) {
                result.append(row)
            } else if remaining > .zero {
                result.append(row)
                remaining -= 1
            }
            if result.count == limit { break }
        }
        return result[...]
    }
}
