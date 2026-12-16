import Foundation

/// A display-only index over the full snapshot. A date filter can omit a
/// task's relatives, and the local archive can have a different sibling order.
struct OmniTaskTree: Sendable {
    let schedules: OmniPlanSchedules
    private let items: [PlanItem]
    private var localParents = [UUID: Int]()
    private var localChildren = [UUID: [PlanItem]]()
    private var positions = [String: Int]()
    private var parentPositions = [String: Int]()
    private var childrenByParent = [String: [PlanItem]]()

    init(catalog: OmniCatalog?, items: [PlanItem], includeCancelled: Bool = true) throws {
        try Task.checkCancellation()
        self.items = items
        // Keep local and external identities separate even with no extension.
        if items.contains(where: { $0.localParentID != nil }) {
            let tree = try LocalTaskTree(items)
            var offsets = [UUID: Int]()
            for (offset, item) in items.enumerated() where item.origin == .local {
                if includeCancelled || item.status.countsAsWork { offsets[item.id] = offset }
            }
            for item in items where item.origin == .local && offsets[item.id] != nil {
                var parent = item.localParentID
                while let id = parent, offsets[id] == nil { parent = tree.records[id]?.localParentID }
                guard let parent, let offset = offsets[parent] else { continue }
                localParents[item.id] = offset
                localChildren[parent, default: []].append(item)
            }
        }
        guard let catalog else {
            schedules = OmniPlanSchedules()
            return
        }
        // Validate even hidden branches before following any parent links.
        try catalog.validate(items: items)
        schedules = try OmniPlanSchedules(validated: catalog, items: items)
        var identities = Set<UUID>()
        for (offset, item) in items.enumerated() where item.origin == .omniFocus && !item.missing {
            try Task.checkCancellation()
            try item.validate()
            guard let remote = item.remoteID, identities.insert(item.id).inserted else {
                throw PlanArchivePolicy.invalidSync
            }
            if includeCancelled || item.status.countsAsWork { positions[remote] = offset }
        }

        for id in catalog.taskIDs {
            try Task.checkCancellation()
            guard let child = positions[id] else { continue }
            // As in Projects, keep active descendants of a hidden cancelled
            // group under the nearest visible ancestor. Never change the catalog.
            var parent = catalog.parents[id]
            while let key = parent, positions[key] == nil { parent = catalog.parents[key] }
            guard let parent, let offset = positions[parent] else { continue }
            parentPositions[id] = offset
            childrenByParent[parent, default: []].append(items[child])
        }
    }

    func children(of item: PlanItem) -> [PlanItem] {
        if item.origin == .local { return localChildren[item.id] ?? [] }
        guard let id = identifier(of: item) else { return [] }
        return childrenByParent[id] ?? []
    }

    func parent(of item: PlanItem) -> PlanItem? {
        if item.origin == .local { return localParents[item.id].map { items[$0] } }
        guard let id = identifier(of: item), let offset = parentPositions[id] else { return nil }
        return items[offset]
    }

    private func identifier(of item: PlanItem) -> String? {
        guard item.origin == .omniFocus, !item.missing, let id = item.remoteID,
              let offset = positions[id], items[offset].id == item.id else { return nil }
        return id
    }
}
