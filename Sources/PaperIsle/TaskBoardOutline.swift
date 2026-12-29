import Foundation

/// A lane contributes leaf IDs. A general list may also contain an actionable
/// parent. Only absent ancestors become headers, shared within one section.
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
        static let taskContribution = 1
        static let parentField = "上级任务名"
    }

    private enum Mode {
        case leavesOnly
        case tasks
    }

    private enum Visit {
        case enter(id: UUID, depth: Int)
        case exit(rowIndex: Int, startTasks: Int)
    }

    let rows: [Row]
    private let parentByID: [UUID: UUID]

    init(
        ids: [UUID],
        parents: [UUID: UUID],
        titles: [UUID: String]
    ) throws {
        try self.init(ids: ids, parents: parents, titles: titles, mode: .leavesOnly)
    }

    init(
        tasks ids: [UUID],
        parents: [UUID: UUID],
        titles: [UUID: String]
    ) throws {
        try self.init(ids: ids, parents: parents, titles: titles, mode: .tasks)
    }

    private init(
        ids: [UUID],
        parents: [UUID: UUID],
        titles: [UUID: String],
        mode: Mode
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

        var nodeSet: Set<UUID> = []
        nodeSet.reserveCapacity(ids.count)
        for nodeID in ids {
            try Task.checkCancellation()
            let titleAllowed = mode == .tasks || titles[nodeID] == nil
            guard titleAllowed,
                  nodeSet.insert(nodeID).inserted else {
                throw TaskBoardPolicy.invalidHierarchy
            }
        }

        var rootChildren: [UUID] = []
        var childrenByParent: [UUID: [UUID]] = [:]
        var validatedDepth: [UUID: Int] = [:]
        var validatedParents: Set<UUID> = []
        var visibleParents: [UUID: UUID] = [:]

        for nodeID in ids {
            try Task.checkCancellation()

            if validatedDepth[nodeID] != nil {
                continue
            }

            var segment: [UUID] = []
            var visiting: Set<UUID> = [nodeID]
            var anchor: UUID?
            var current = parents[nodeID]

            while let groupID = current {
                try Task.checkCancellation()

                if mode == .leavesOnly, nodeSet.contains(groupID) {
                    throw TaskBoardPolicy.invalidHierarchy
                }
                guard visiting.insert(groupID).inserted else {
                    throw TaskBoardPolicy.invalidHierarchy
                }
                if validatedParents.insert(groupID).inserted {
                    guard let title = titles[groupID] else {
                        throw TaskBoardPolicy.invalidHierarchy
                    }
                    try PlanPolicy.check(title, Layout.parentField, limit: PlanPolicy.maxTitle)
                }
                if validatedDepth[groupID] != nil {
                    anchor = groupID
                    break
                }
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
            guard segment.count < maxItems - validatedDepth.count else {
                throw TaskBoardPolicy.invalidHierarchy
            }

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

            validatedDepth[nodeID] = depth
            if let directParent = previous {
                childrenByParent[directParent, default: []].append(nodeID)
                visibleParents[nodeID] = directParent
            } else {
                rootChildren.append(nodeID)
            }
        }

        var flatRows: [Row] = []
        flatRows.reserveCapacity(validatedDepth.count)
        var stack: [Visit] = []
        stack.reserveCapacity(rootChildren.count)
        for id in rootChildren.reversed() {
            stack.append(.enter(id: id, depth: Layout.rootDepth))
        }

        var seenTasks = Layout.zeroCount
        while let visit = stack.popLast() {
            try Task.checkCancellation()

            switch visit {
            case .enter(let id, let depth):
                let isActual = nodeSet.contains(id)
                if let children = childrenByParent[id], !children.isEmpty {
                    let rowTitle: String?
                    if isActual {
                        rowTitle = nil
                    } else {
                        guard let title = titles[id] else {
                            throw TaskBoardPolicy.invalidHierarchy
                        }
                        rowTitle = title
                    }
                    let rowIndex = flatRows.count
                    flatRows.append(
                        Row(id: id, depth: depth, title: rowTitle, count: Layout.zeroCount)
                    )
                    stack.append(.exit(rowIndex: rowIndex, startTasks: seenTasks))
                    let childDepth = depth + Layout.depthStep
                    for childID in children.reversed() {
                        stack.append(.enter(id: childID, depth: childDepth))
                    }
                } else {
                    guard isActual else {
                        throw TaskBoardPolicy.invalidHierarchy
                    }
                    flatRows.append(
                        Row(id: id, depth: depth, title: nil, count: Layout.zeroCount)
                    )
                    seenTasks += Layout.taskContribution
                }

            case .exit(let rowIndex, let startTasks):
                let existing = flatRows[rowIndex]
                flatRows[rowIndex] = Row(
                    id: existing.id,
                    depth: existing.depth,
                    title: existing.title,
                    count: seenTasks - startTasks
                )
                if nodeSet.contains(existing.id) {
                    seenTasks += Layout.taskContribution
                }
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
            if row.count > Layout.zeroCount, collapsed.contains(row.id) {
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
