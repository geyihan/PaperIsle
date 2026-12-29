import Foundation

/// Each lane contributes its ordered leaf IDs. Only their reachable ancestors
/// become headers, ordered by first encounter and shared within this lane.
struct TaskBoardOutline: Sendable {
    struct Row: Identifiable, Equatable, Sendable {
        let id: UUID
        let depth: Int
        let title: String?
        let count: Int
    }

    private enum Layout {
        static let rootDepth = 0
        static let beforeRootDepth = -1
        static let depthStep = 1
        static let zeroCount = 0
        static let leafContribution = 1
        static let parentField = "上级任务名"
    }

    private enum Visit {
        case enter(id: UUID, depth: Int)
        case exit(rowIndex: Int, startLeaves: Int)
    }

    let rows: [Row]
    private let parentByID: [UUID: UUID]

    init(
        ids: [UUID],
        parents: [UUID: UUID],
        titles: [UUID: String]
    ) throws {
        try Task.checkCancellation()

        let maxItems = PlanPolicy.maxItems
        let maxDepth = PlanPolicy.maxDepth
        guard ids.count <= maxItems,
              parents.count <= maxItems,
              titles.count <= maxItems else {
            throw TaskBoardPolicy.invalidHierarchy
        }

        if ids.isEmpty {
            rows = []
            parentByID = [:]
            return
        }

        var leafSet: Set<UUID> = []
        leafSet.reserveCapacity(ids.count)
        for leafID in ids {
            try Task.checkCancellation()
            guard titles[leafID] == nil,
                  leafSet.insert(leafID).inserted else {
                throw TaskBoardPolicy.invalidHierarchy
            }
        }

        var rootChildren: [UUID] = []
        var childrenByParent: [UUID: [UUID]] = [:]
        var validatedDepth: [UUID: Int] = [:]
        var visibleParents: [UUID: UUID] = [:]
        var totalNodeCount = ids.count

        for leafID in ids {
            try Task.checkCancellation()

            var segment: [UUID] = []
            var visiting: Set<UUID> = []
            var anchor: UUID?
            var current = parents[leafID]

            while let groupID = current {
                try Task.checkCancellation()

                guard !leafSet.contains(groupID) else {
                    throw TaskBoardPolicy.invalidHierarchy
                }
                if validatedDepth[groupID] != nil {
                    anchor = groupID
                    break
                }
                guard visiting.insert(groupID).inserted else {
                    throw TaskBoardPolicy.invalidHierarchy
                }
                guard let title = titles[groupID] else {
                    throw TaskBoardPolicy.invalidHierarchy
                }
                try PlanPolicy.check(title, Layout.parentField, limit: PlanPolicy.maxTitle)
                guard segment.count < maxDepth else {
                    throw TaskBoardPolicy.invalidHierarchy
                }
                segment.append(groupID)
                current = parents[groupID]
            }

            let baseDepth: Int
            if let anchor, let anchorDepth = validatedDepth[anchor] {
                baseDepth = anchorDepth
            } else {
                baseDepth = Layout.beforeRootDepth
            }
            let startDepth = baseDepth + Layout.depthStep
            guard startDepth <= maxDepth,
                  segment.count <= maxDepth - startDepth else {
                throw TaskBoardPolicy.invalidHierarchy
            }
            guard segment.count <= maxItems - totalNodeCount else {
                throw TaskBoardPolicy.invalidHierarchy
            }
            totalNodeCount += segment.count

            var previous = anchor
            var depth = startDepth
            for groupID in segment.reversed() {
                validatedDepth[groupID] = depth
                if let parent = previous {
                    childrenByParent[parent, default: []].append(groupID)
                    visibleParents[groupID] = parent
                } else {
                    rootChildren.append(groupID)
                }
                previous = groupID
                depth += Layout.depthStep
            }

            if let directParent = previous {
                childrenByParent[directParent, default: []].append(leafID)
                visibleParents[leafID] = directParent
            } else {
                rootChildren.append(leafID)
            }
        }

        var flatRows: [Row] = []
        flatRows.reserveCapacity(totalNodeCount)
        var stack: [Visit] = []
        stack.reserveCapacity(rootChildren.count)
        for id in rootChildren.reversed() {
            stack.append(.enter(id: id, depth: Layout.rootDepth))
        }

        var seenLeaves = Layout.zeroCount
        while let visit = stack.popLast() {
            try Task.checkCancellation()

            switch visit {
            case .enter(let id, let depth):
                if let children = childrenByParent[id], !children.isEmpty {
                    guard let title = titles[id] else {
                        throw TaskBoardPolicy.invalidHierarchy
                    }
                    let rowIndex = flatRows.count
                    flatRows.append(
                        Row(id: id, depth: depth, title: title, count: Layout.zeroCount)
                    )
                    stack.append(.exit(rowIndex: rowIndex, startLeaves: seenLeaves))
                    let childDepth = depth + Layout.depthStep
                    for childID in children.reversed() {
                        stack.append(.enter(id: childID, depth: childDepth))
                    }
                } else {
                    flatRows.append(
                        Row(id: id, depth: depth, title: nil, count: Layout.zeroCount)
                    )
                    seenLeaves += Layout.leafContribution
                }

            case .exit(let rowIndex, let startLeaves):
                let existing = flatRows[rowIndex]
                flatRows[rowIndex] = Row(
                    id: existing.id,
                    depth: existing.depth,
                    title: existing.title,
                    count: seenLeaves - startLeaves
                )
            }
        }

        rows = flatRows
        parentByID = visibleParents
    }

    func visible(collapsed: Set<UUID>) -> [Row] {
        guard !collapsed.isEmpty else {
            return rows
        }
        var result: [Row] = []
        result.reserveCapacity(rows.count)
        var hiddenDepth: Int?
        for row in rows {
            if let limit = hiddenDepth {
                if row.depth > limit {
                    continue
                }
                hiddenDepth = nil
            }
            result.append(row)
            if row.title != nil, collapsed.contains(row.id) {
                hiddenDepth = row.depth
            }
        }
        return result
    }

    func ancestors(of id: UUID) -> Set<UUID> {
        var result: Set<UUID> = []
        var current = parentByID[id]
        while let parent = current {
            guard result.insert(parent).inserted else {
                break
            }
            current = parentByID[parent]
        }
        return result
    }
}
