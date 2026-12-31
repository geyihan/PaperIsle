import Foundation
import IsleCore

/// Immutable, read-only task semantics shared by plan views.
///
/// The snapshot is scoped to one validated plan generation. It contains no
/// write capability and can be discarded safely when the generation changes.
struct PlanDerivedSnapshot: Sendable {
    struct Action: Identifiable, Equatable, Sendable {
        let item: PlanItem
        let parentID: UUID?
        let ancestorIDs: [UUID]
        let ancestorTitles: [String]
        let effectiveDue: Date?
        let availability: PlanAvailability
        let blockedByDependency: Bool
        let projectID: String?
        let tagIDs: [String]

        var id: UUID { item.id }
    }

    private enum Limits {
        static let maxParentDepth = PlanPolicy.maxDepth
    }

    let generation: UUID?
    let now: Date
    let actions: [UUID: Action]
    let children: [UUID: [UUID]]
    let roots: [UUID]
    let projectIDs: [String: [UUID]]
    let tagIDs: [String: [UUID]]
    private let catalog: OmniCatalog?
    private let projectStatuses: [String: OmniCatalog.ProjectStatus]
    private let blockedDependencies: Set<UUID>

    init(items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences = .init(),
         dependencies: [PlanDependency] = [], now: Date, generation: UUID? = nil) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems,
              dependencies.count <= PlanDependencyValidator.maxDependencies else {
            throw PlanArchivePolicy.full
        }
        try PlanPolicy.validateDate(now)
        try PlanDependencyValidator.validate(dependencies, items: items)
        try catalog?.validate(items: items)

        var byID = [UUID: PlanItem](), order = [UUID]()
        byID.reserveCapacity(items.count)
        order.reserveCapacity(items.count)
        for item in items {
            try Task.checkCancellation()
            guard byID.updateValue(item, forKey: item.id) == nil else {
                throw PlanArchivePolicy.invalidSync
            }
            try item.validate()
            order.append(item.id)
        }

        let tree = try OmniTaskTree(catalog: catalog, items: items, includeCancelled: true)
        let timeIndex = PlanTimeIndex(items: items, catalog: catalog, dependencies: dependencies)
        let graph = try ActionSnapshot(items: items, catalog: catalog, preferences: preferences,
                                       dependencies: dependencies, now: now)
        let deadlineIndex = GanttDateBounds.Index(items: byID, catalog: catalog)
        let referenceDay = PlanPolicy.calendar.startOfDay(for: now)

        var actions = [UUID: Action](), children = [UUID: [UUID]]()
        var roots = [UUID](), projectIDs = [String: [UUID]](), tagIDs = [String: [UUID]]()
        actions.reserveCapacity(items.count)
        children.reserveCapacity(items.count)

        for id in order {
            try Task.checkCancellation()
            guard let item = byID[id] else { throw PlanArchivePolicy.invalidSync }
            var ancestorIDs = [UUID](), ancestorTitles = [String](), visited = Set<UUID>()
            var current = item
            var parentID: UUID?
            while let parent = tree.parent(of: current) {
                guard parent.id != current.id, visited.insert(parent.id).inserted,
                      visited.count <= Limits.maxParentDepth else {
                    throw PlanArchivePolicy.invalidSync
                }
                parentID = parentID ?? parent.id
                ancestorIDs.append(parent.id)
                ancestorTitles.append(parent.title)
                current = parent
            }
            if let parentID {
                children[parentID, default: []].append(item.id)
            } else {
                roots.append(item.id)
            }

            let effectiveDue = graph.actions[item.id]?.due
                ?? ((try? deadlineIndex.resolve(item))?.deadline(item.due) ?? item.due)
            let blocked = timeIndex.blocked.contains(item.id)
            let availability = PlanTimeModel.availability(
                for: item,
                referenceDay: referenceDay,
                catalog: catalog,
                projectStatuses: timeIndex.statuses,
                blockedByDependency: timeIndex.blocked,
                calendar: PlanPolicy.calendar
            )
            let action = Action(item: item, parentID: parentID, ancestorIDs: ancestorIDs,
                                ancestorTitles: ancestorTitles, effectiveDue: effectiveDue,
                                availability: availability, blockedByDependency: blocked,
                                projectID: item.project?.id, tagIDs: item.tags.map(\.id))
            actions[id] = action
            if let projectID = item.project?.id { projectIDs[projectID, default: []].append(id) }
            for tagID in item.tags.map(\.id) { tagIDs[tagID, default: []].append(id) }
        }

        self.generation = generation
        self.now = now
        self.actions = actions
        self.children = children
        self.roots = roots
        self.projectIDs = projectIDs
        self.tagIDs = tagIDs
        self.catalog = catalog
        self.projectStatuses = timeIndex.statuses
        self.blockedDependencies = timeIndex.blocked
    }

    func action(for id: UUID) -> Action? { actions[id] }

    func parent(of id: UUID) -> Action? {
        guard let parentID = actions[id]?.parentID else { return nil }
        return actions[parentID]
    }

    func children(of id: UUID) -> [Action] {
        (children[id] ?? []).compactMap { actions[$0] }
    }

    func availability(for id: UUID, referenceDay: Date,
                      calendar: Calendar = PlanPolicy.calendar) -> PlanAvailability? {
        guard let action = actions[id] else { return nil }
        return PlanTimeModel.availability(
            for: action.item, referenceDay: referenceDay, catalog: catalog,
            projectStatuses: projectStatuses, blockedByDependency: blockedDependencies,
            calendar: calendar
        )
    }

    func isCurrent(_ generation: UUID?) -> Bool {
        self.generation == generation
    }

    /// Unversioned snapshots are suitable for read-only projection. A
    /// versioned snapshot must belong to the same plan generation before it
    /// reaches a view that can later submit a write.
    func requireCompatible(with generation: UUID) throws {
        guard self.generation == nil || self.generation == generation else {
            throw PlanArchivePolicy.stale
        }
    }
}
