import Foundation
import OSLog

/// A display-only preorder of the focused branch. Keep cancelled groups in
/// place so a visible child always refers to its actual parent.
struct FocusChildrenHierarchy: Sendable {
    struct Row: Identifiable, Sendable {
        let item: PlanItem
        /// Direct children have no indentation. The focused task has its own header.
        let depth: Int
        let parentID: UUID
        let hasChildren: Bool
        var id: UUID { item.id }
    }

    private enum Rule {
        static let depthStep = 1
    }

    let rows: [Row]
    let ancestors: [PlanItem]

    init(root: PlanItem, items: [PlanItem], catalog: OmniCatalog?) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard !root.missing, root.origin != .omniFocus || catalog != nil else { throw PlanArchivePolicy.stale }

        // Check identity across origins, including removed rows retained for review.
        // The task UUID alone may survive an OmniFocus occurrence change.
        var remaining = Set<UUID>(), instances = Set<UUID>(), remoteIDs = Set<String>()
        var found = false
        for item in items {
            try Task.checkCancellation()
            guard remaining.insert(item.id).inserted, instances.insert(item.reviewIdentity).inserted else {
                throw PlanArchivePolicy.invalidSync
            }
            if item.origin == .omniFocus {
                guard let remoteID = item.remoteID, TaskLinkPolicy.validID(remoteID),
                      remoteIDs.insert(remoteID).inserted else { throw PlanArchivePolicy.invalidSync }
            } else if item.remoteID != nil || item.reviewID != nil || item.missing {
                throw PlanArchivePolicy.invalidSync
            }
            if item.id == root.id { found = item == root }
            // OmniTaskTree validates live external rows when given a catalog.
            if item.origin == root.origin && item.origin != .omniFocus { try item.validate() }
        }
        guard found, remaining.remove(root.id) != nil else { throw PlanArchivePolicy.stale }

        // Validate the complete forest once, before taking the focused subtree.
        // A local focus session does not depend on the external directory.
        let tree = try OmniTaskTree(catalog: root.origin == .omniFocus ? catalog : nil, items: items)
        var chain = [PlanItem]()
        var cursor = root
        while let parent = tree.parent(of: cursor) {
            guard chain.count < PlanPolicy.maxDepth, remaining.remove(parent.id) != nil else {
                throw PlanArchivePolicy.invalidSync
            }
            chain.append(parent)
            cursor = parent
        }
        ancestors = chain
        var stack = tree.children(of: root).reversed().map { (item: $0, depth: Int.zero, parentID: root.id) }
        var result = [Row]()
        while let node = stack.popLast() {
            try Task.checkCancellation()
            guard node.item.origin == root.origin, !node.item.missing,
                  remaining.remove(node.item.id) != nil else { throw PlanArchivePolicy.invalidSync }
            let children = tree.children(of: node.item)
            result.append(Row(item: node.item, depth: node.depth, parentID: node.parentID,
                              hasChildren: !children.isEmpty))
            for child in children.reversed() {
                stack.append((child, node.depth + Rule.depthStep, node.item.id))
            }
        }
        try Task.checkCancellation()
        rows = result
        PlanArchivePolicy.log.debug("Focus task hierarchy built, descendants=\(result.count)")
    }
}
