import CryptoKit
import Foundation
import IsleCore

/// Relate a current outline to a previously confirmed source. This never
/// searches the host for tasks or treats a missing line as a delete request.
struct SOPMatching: Sendable {
    let matched: [Int: SOPBinding.Node]
    let ambiguous: Set<Int>
    /// Includes historical rows whose possible replacements are ambiguous.
    let removed: [SOPBinding.Node]

    private struct Signature<Parent: Hashable>: Hashable {
        let parent: Parent?
        let title: Data
    }

    /// Count all siblings at the time of selection, including checked and
    /// unselected steps. Later a lone surviving line might be the other one.
    static func duplicatePositions(in outline: SOPOutline) -> Set<Int> {
        let groups = Dictionary(grouping: outline.inspectionNodes) {
            Signature(parent: $0.parentID, title: SOPBinding.digest($0.title))
        }
        return Set(groups.values.filter { $0.count > OmniWritePolicy.one }.flatMap { $0.map(\.id) })
    }

    init(binding: SOPBinding?, nodes: [SOPOutline.Node], edition: Data) throws {
        try Task.checkCancellation()
        guard edition.count == SHA256.byteCount else { throw SOPOutline.Policy.invalid }
        let keys = try Self.signatures(nodes)
        try binding?.validate()
        let history = binding?.nodes ?? []
        let counts = Dictionary(grouping: keys, by: { $0 })
        var anchors = [Int: SOPBinding.Node]()
        var siblings = [Signature<UUID>: [SOPBinding.Node]]()
        for row in history {
            try Task.checkCancellation()
            if row.edition == edition { anchors[row.position] = row }
            let key = Signature(parent: row.parent, title: row.source)
            siblings[key, default: []].append(row)
        }

        var matches = [Int: SOPBinding.Node]()
        var claimed = Set<UUID>()
        for (node, key) in zip(nodes, keys) {
            try Task.checkCancellation()
            let parent = node.parentID.flatMap { matches[$0]?.id }
            guard node.parentID == nil || parent != nil else { continue }
            let heading = node.kind == .heading
            let candidate: SOPBinding.Node
            if let anchor = anchors[node.id] {
                guard anchor.parent == parent, anchor.heading == heading,
                      anchor.source == key.title else { continue }
                candidate = anchor
            } else {
                // Offsets become meaningless when the original bytes change.
                // Check uniqueness in both full sibling sets, never the subset
                // remaining after earlier selections or a position tie-break.
                let lookup = Signature(parent: parent, title: key.title)
                guard counts[key]?.count == 1, let group = siblings[lookup], group.count == 1,
                      let only = group.first, only.duplicate != true, only.edition != edition,
                      only.heading == heading else { continue }
                candidate = only
            }
            guard claimed.insert(candidate.id).inserted else { throw SOPJournal.Policy.stale }
            matches[node.id] = candidate
        }

        // Resolve additions only after all unchanged siblings have been
        // matched. An insertion above an existing step must not look like a
        // rename, but a missing sibling or a moved title needs human review.
        let missing = history.filter { !claimed.contains($0.id) }
        let parents = Set(missing.map(\.parent))
        let titles = Set(missing.map(\.source))
        var uncertain = Set<Int>()
        for (node, key) in zip(nodes, keys) where matches[node.id] == nil {
            try Task.checkCancellation()
            let parent = node.parentID.flatMap { matches[$0]?.id }
            let oldBranch = node.parentID == nil || parent != nil
            if node.parentID.map(uncertain.contains) == true || anchors[node.id] != nil ||
                titles.contains(key.title) || (oldBranch && parents.contains(parent)) {
                uncertain.insert(node.id)
            }
        }
        matched = matches
        ambiguous = uncertain
        removed = missing
    }

    /// Require the complete parent-first tree before building lookup tables.
    /// Reject duplicate offsets, reopened branches and unbounded input.
    private static func signatures(_ nodes: [SOPOutline.Node]) throws -> [Signature<Int>] {
        guard nodes.count <= SOPOutline.Policy.limit else { throw SOPOutline.Policy.full }
        var result = [Signature<Int>]()
        var stack = [SOPOutline.Node]()
        var previous: SOPOutline.Node?
        for node in nodes {
            try Task.checkCancellation()
            guard (.zero..<Policy.maxRecord).contains(node.id),
                  node.line >= SOPOutline.Policy.firstLine,
                  previous.map({ node.id > $0.id && node.line > $0.line }) ?? true,
                  (.zero..<PlanPolicy.maxDepth).contains(node.depth), node.depth <= stack.count
            else { throw SOPOutline.Policy.invalid }
            stack.removeLast(stack.count - node.depth)
            guard stack.last?.id == node.parentID, node.kind != .heading || stack.last?.kind != .step
            else { throw SOPOutline.Policy.invalid }
            try PlanPolicy.check(node.title, SOPOutline.Policy.field, limit: PlanPolicy.maxTitle)
            result.append(Signature(parent: node.parentID, title: SOPBinding.digest(node.title)))
            previous = node
            stack.append(node)
        }
        return result
    }
}
