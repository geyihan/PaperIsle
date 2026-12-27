import Foundation
import IsleCore

extension SOPJournal {
    /// Adopt one explicitly linked task from a pre-mapping import. No host
    /// search, automatic title-based claiming, or overwrite of an existing ID.
    @MainActor
    func adopt(_ before: Snapshot, preview: SOPPreview, project: String, position: Int,
               link: String, model: Workspace) async throws -> Snapshot {
        let remote = try TaskLinkPolicy.taskID(link)
        guard before.run == nil, home == model.files.home,
              preview.projects.labels[project] != nil, preview.projects.writable,
              let node = preview.outline.nodes.first(where: { $0.id == position })
        else { throw Policy.stale }
        try await preview.recheck(model)
        let lease = try OmniWriteCheckpoint(home: home).acquire()
        defer { withExtendedLifetime(lease) {} }
        guard try lease.pending() == nil, let catalog = model.plans.catalog,
              let row = model.plans.items.first(where: { $0.remoteID == remote && !$0.missing }),
              row.origin == .omniFocus, row.project?.id == project, row.status == .todo,
              try SOPTaskAttributes(node, catalog: catalog, zone: .current).matches(row, catalog: catalog),
              catalog.displayOnly?.contains(remote) == false, catalog.completionStates?[remote]?.repeating != true,
              ExistingTaskLink.isCurrent(remote, catalog: catalog) else { throw Policy.stale }
        let key = preview.source.key, folders = preview.projects.folders(of: project)
        // An explicit link may recover a retired receipt for its original
        // document. It cannot reassign one to a new source or occurrence.
        guard before.retired?.allowsAdoption(remote, instance: row.reviewIdentity, key: key, project: project) != false,
              !before.bindings.contains(where: {
                  $0.nodes.contains { $0.remote == remote || $0.instance == row.reviewIdentity }
              }) else { throw Policy.stale }
        let old = before.binding(key, project)
        var binding = old ?? SOPBinding(id: UUID(), key: key, project: project, folders: folders, nodes: [])
        let outline = preview.outline
        let comparison = try SOPMatching(binding: old, nodes: outline.inspectionNodes, edition: outline.edition)
        guard !comparison.ambiguous.contains(position) else { throw Policy.ambiguous }
        let matched = comparison.matched
        let parent = node.parentID.flatMap { matched[$0] }
        guard binding.folders == folders, matched[position] == nil,
              node.parentID == nil || parent != nil, catalog.parents[remote] == parent?.remote
        else { throw Policy.stale }
        var resolver = SOPTaskAttributes.Resolver(catalog: catalog, zone: .current)
        var ancestor = node.parentID
        while let offset = ancestor {
            guard let bound = matched[offset],
                  let live = model.plans.items.first(where: { $0.remoteID == bound.remote && !$0.missing }),
                  live.reviewIdentity == bound.instance, live.project?.id == project, live.status == .todo,
                  live.origin == .omniFocus, catalog.displayOnly?.contains(bound.remote) == false,
                  catalog.completionStates?[bound.remote]?.repeating != true,
                  ExistingTaskLink.isCurrent(bound.remote, catalog: catalog),
                  let source = outline.nodes.first(where: { $0.id == offset }),
                  try SOPTaskAttributes(source, resolver: &resolver).matches(live, resolver: resolver),
                  catalog.parents[bound.remote] == source.parentID.flatMap({ matched[$0]?.remote })
            else { throw Policy.stale }
            ancestor = source.parentID
        }
        let hash = SOPBinding.digest(node.title)
        binding.nodes.append(.init(id: UUID(), parent: parent?.id, remote: remote, instance: row.reviewIdentity,
                                   position: position, edition: outline.edition, source: hash, external: SOPBinding.digest(row.title),
                                   heading: node.kind == .heading,
                                   duplicate: SOPMatching.duplicatePositions(in: outline).contains(position) ? true : nil))
        var next = before.bindings.filter { $0.id != binding.id }
        next.append(binding)
        return try saveBindings(next, replacing: before, preview: preview, model: model)
    }
}

extension SOPRun {
    func allowsAdoption(_ remote: String, instance: UUID, key: EntryKey, project: String) -> Bool {
        guard let index = confirmed.firstIndex(of: remote) else { return !instances.contains(instance) }
        return self.key == key && self.project == project && instances.indices.contains(index) &&
            instances[index] == instance
    }
}
