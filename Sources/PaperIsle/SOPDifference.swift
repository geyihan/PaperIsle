import Foundation
import IsleCore

/// An inspection result, never an edit request. Only a confirmed mapping may
/// carry a remote identifier. A possible rename is display-only.
struct SOPDifference: Sendable {
    enum Status: String, Sendable {
        case unchanged, added, sourceChanged, externalChanged, conflict
        case completion, missing, removed, ambiguous, skipped

        var label: String {
            switch self {
            case .unchanged: "一致"
            case .added: "新增"
            case .sourceChanged: "疑似改名"
            case .externalChanged: "外部变化"
            case .conflict: "双方变化"
            case .completion: "完成状态不同"
            case .missing: "关联失效"
            case .removed: "原文移除"
            case .ambiguous: "待辨认"
            case .skipped: "已跳过"
            }
        }
    }

    struct Row: Identifiable, Sendable {
        let id: UUID
        let position: Int?
        let line: Int?
        let original: String?
        let external: String?
        let status: Status
        let remote: String?
        var sourceDone: Bool? = nil
        var externalDone: Bool? = nil
    }
    let rows: [Row]

    init(preview: SOPPreview, project: String, binding: SOPBinding?, items: [PlanItem],
         catalog: OmniCatalog) throws {
        try Task.checkCancellation()
        guard preview.permit.current, preview.outline.matches(preview.source.body),
              SOPRun.validID(project), preview.projects.labels[project] != nil,
              binding == nil || (binding?.key == preview.source.key && binding?.project == project &&
                                 binding?.folders == preview.projects.folders(of: project))
        else { throw SOPJournal.Policy.stale }
        // Reconstruct live membership, intersecting it with the already-scoped
        // preview. Never fall back to a different project or a display name.
        let current = try SOPProjects(items: items, catalog: catalog, work: .init(),
                                      customer: preview.customer, inspecting: true)
        guard let facet = current.options.first(where: { $0.id == project }),
              preview.projects.options.contains(facet),
              current.folders(of: project) == preview.projects.folders(of: project)
        else { throw SOPJournal.Policy.stale }
        let nodes = preview.outline.inspectionNodes
        let match = try SOPMatching(binding: binding, nodes: nodes, edition: preview.outline.edition)
        let visible = try Self.visible(binding: binding, items: items, catalog: catalog)
        let unmatched = nodes.filter { match.matched[$0.id] == nil }
        let additions = Dictionary(grouping: unmatched, by: \.parentID)
        let removals = Dictionary(grouping: match.removed, by: \.parent)
        let priorTitles = Set((binding?.nodes ?? []).map(\.source))
        let currentTitles = Set(nodes.map { SOPBinding.digest($0.title) })
        let active = Set(preview.outline.nodes.map(\.id))
        var resolver = SOPTaskAttributes.Resolver(catalog: catalog, zone: .current,
                                                  indexTasks: !match.matched.isEmpty)
        var candidates = Set<UUID>(), usable = Set<Int>(), output = [Row]()
        for node in nodes {
            try Task.checkCancellation()
            let parentUsable = node.parentID.map(usable.contains) ?? true
            let paired = match.matched[node.id]
            var external: String?, remote: String?
            var externalDone: Bool?
            let status: Status
            if let paired {
                if let item = visible[paired.id] {
                    external = item.title
                    externalDone = item.status == .done
                    remote = paired.remote
                    let expected = try? SOPTaskAttributes(node, resolver: &resolver)
                    let changed = paired.external != SOPBinding.digest(item.title) ||
                        (item.status == .todo && (expected.map { !$0.matches(item, resolver: resolver) } ?? false))
                    if expected == nil && !node.skipped {
                        status = .ambiguous
                    } else if changed {
                        status = node.done ? .conflict : .externalChanged
                    } else if node.done != (item.status == .done) {
                        status = .completion
                    } else {
                        status = node.skipped && !node.done ? .skipped : .unchanged
                    }
                    if parentUsable, !changed, active.contains(node.id), item.status == .todo,
                       expected?.title.utf8.elementsEqual(item.title.utf8) == true {
                        usable.insert(node.id)
                    }
                } else {
                    status = .missing
                }
            } else if node.done || node.skipped || !active.contains(node.id) {
                status = .skipped
            } else if match.ambiguous.contains(node.id) {
                let parent = node.parentID.flatMap { match.matched[$0]?.id }
                // Require one unmatched sibling on each side. A title found
                // elsewhere may be a move or a duplicate, never guess its pair.
                if node.parentID == nil || parent != nil,
                   additions[node.parentID]?.count == 1, let prior = removals[parent], prior.count == 1,
                   let old = prior.first, old.duplicate != true, old.heading == (node.kind == .heading),
                   !priorTitles.contains(SOPBinding.digest(node.title)), !currentTitles.contains(old.source),
                   let item = visible[old.id] {
                    candidates.insert(old.id)
                    external = item.title
                    externalDone = item.status == .done
                    status = old.external == SOPBinding.digest(item.title) && item.status == .todo
                        ? .sourceChanged : .conflict
                } else {
                    status = .ambiguous
                }
            } else if parentUsable {
                status = .added
                usable.insert(node.id)
            } else {
                status = .ambiguous
            }
            output.append(Row(id: paired?.id ?? UUID(), position: node.id, line: node.line,
                              original: node.title, external: external, status: status, remote: remote,
                              sourceDone: node.done, externalDone: externalDone))
        }
        for old in match.removed where !candidates.contains(old.id) {
            try Task.checkCancellation()
            let item = visible[old.id]
            output.append(Row(id: old.id, position: nil, line: nil, original: nil, external: item?.title,
                              status: item == nil ? .missing : .removed, remote: item?.remoteID,
                              externalDone: item.map { $0.status == .done }))
        }
        try Task.checkCancellation()
        guard preview.permit.current else { throw SOPJournal.Policy.stale }
        rows = output
    }

    /// Check the entire historical path, in parent-first order. Even a child
    /// whose own ID is unchanged is hidden when its ancestor left the scope.
    private static func visible(binding: SOPBinding?, items: [PlanItem],
                                catalog: OmniCatalog) throws -> [UUID: PlanItem] {
        guard let binding else { return [:] }
        let wanted = Set(binding.nodes.map(\.remote))
        var itemsByRemote = [String: PlanItem](), ids = Set<UUID>(), instances = Set<UUID>()
        for item in items {
            try Task.checkCancellation()
            guard ids.insert(item.id).inserted, instances.insert(item.reviewIdentity).inserted
            else { throw PlanArchivePolicy.invalidSync }
            guard item.project?.id == binding.project, let id = item.remoteID, wanted.contains(id),
                  ExistingTaskLink.canAttach(item, catalog: catalog),
                  catalog.displayOnly?.contains(id) == false, catalog.completionStates?[id]?.repeating != true
            else { continue }
            guard itemsByRemote.updateValue(item, forKey: id) == nil else { throw PlanArchivePolicy.invalidSync }
        }
        var result = [UUID: PlanItem]()
        for old in binding.nodes {
            try Task.checkCancellation()
            let parent = old.parent.flatMap { result[$0]?.remoteID }
            guard old.parent == nil || parent != nil, catalog.parents[old.remote] == parent,
                  let item = itemsByRemote[old.remote], item.reviewIdentity == old.instance else { continue }
            try PlanPolicy.check(item.title, SOPOutline.Policy.field, limit: PlanPolicy.maxTitle)
            result[old.id] = item
        }
        return result
    }
}
