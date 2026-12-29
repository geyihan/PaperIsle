import Foundation
import IsleCore

/// Display edges for one authorized selection, before partitioning by date,
/// status or section. No permission, schedule or selection is inferred here.
struct PlannerListHierarchy: Sendable {
    private let parents: [UUID: UUID]
    private let titles: [UUID: String]
    static let empty = Self(parents: [:], titles: [:])
    private static let parentField = "上级任务名"

    private init(parents: [UUID: UUID], titles: [UUID: String]) {
        self.parents = parents
        self.titles = titles
    }

    /// The catalog was checked against the complete snapshot upstream. Only
    /// resolve its edges between records that survived the caller's scope.
    init(items: [PlanItem], catalog: OmniCatalog?) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        var remote = [String: UUID]()
        if let catalog, !catalog.parents.isEmpty {
            let allowed = Set(catalog.taskIDs)
            for item in items where item.origin == .omniFocus && !item.missing {
                try Task.checkCancellation()
                guard let key = item.remoteID, allowed.contains(key) else { continue }
                guard remote.updateValue(item.id, forKey: key) == nil else { throw PlanArchivePolicy.invalidSync }
            }
        }
        let access = remote.isEmpty ? nil : OmniCompletionAccess(enabled: true, catalog: catalog)
        try self.init(items: items) { item in
            if item.origin == .local { return item.localParentID }
            guard item.origin == .omniFocus, let key = item.remoteID, remote[key] == item.id,
                  let parent = catalog?.parents[key], let access,
                  access.isHistorical(key) == access.isHistorical(parent) else { return nil }
            return remote[parent]
        }
    }

    /// An existing scoped tree can supply its own direct parent IDs. Missing
    /// endpoints cut the chain, even when a more distant ancestor is visible.
    init(items: [PlanItem], parentID: (PlanItem) -> UUID?) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        var records = [UUID: PlanItem]()
        for item in items where !item.missing {
            try Task.checkCancellation()
            guard records.updateValue(item, forKey: item.id) == nil else { throw PlanArchivePolicy.invalidSync }
        }
        var links = [UUID: UUID](), labels = [UUID: String]()
        for item in records.values {
            try Task.checkCancellation()
            guard let id = parentID(item), let parent = records[id] else { continue }
            guard item.id != id, item.origin == parent.origin, item.project?.id == parent.project?.id,
                  item.origin == .local || item.origin == .omniFocus else { throw PlanArchivePolicy.invalidSync }
            if labels[id] == nil {
                try PlanPolicy.check(parent.title, Self.parentField, limit: PlanPolicy.maxTitle)
                labels[id] = parent.title
            }
            links[item.id] = id
        }
        self.init(parents: links, titles: labels)
    }

    static func scoped(items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences,
                       filter: PlanFilter) throws -> Self {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try Task.checkCancellation()
        guard items.contains(where: { $0.localParentID != nil }) || catalog?.parents.isEmpty == false else {
            return .empty
        }
        let (visible, _) = try DayRoutineModel.inScopeItems(items, catalog: catalog,
                                                           preferences: preferences, filter: filter)
        return try Self(items: visible.filter { $0.status.countsAsWork || filter.includesCancelled },
                        catalog: catalog)
    }

    func restricting(to allowed: Set<UUID>) -> Self {
        guard !parents.isEmpty, !allowed.isEmpty else { return .empty }
        let edges = parents.filter { allowed.contains($0.key) && allowed.contains($0.value) }
        guard !edges.isEmpty else { return .empty }
        return Self(parents: edges, titles: titles.filter { allowed.contains($0.key) })
    }

    var isEmpty: Bool { parents.isEmpty }

    func parentTitle(of id: UUID) -> String? {
        parents[id].flatMap { titles[$0] }
    }

    func outline(for items: [PlanItem]) throws -> TaskBoardOutline {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        return try TaskBoardOutline(tasks: items.map(\.id), parents: parents, titles: titles)
    }
}
