import Foundation
import OSLog

/// The calendar supplies the selection, never the date window. Resolve
/// borrowed dates against the complete snapshot before removing any rows.
struct WorkloadScope: Sendable {
    struct Row: Identifiable, Sendable {
        var id: UUID { item.id }
        let item: PlanItem
        let schedule: OmniPlanSchedule?
        let path: String
    }

    let inputID: UUID
    let rows: [Row]
    let hierarchy: PlannerListHierarchy
    let label: String
    let catalog: OmniCatalog?
    let dependencies: [PlanDependency]
    let allItems: [PlanItem]

    init(items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences, filter: PlanFilter,
         dependencies: [PlanDependency] = [], inputID: UUID = UUID()) throws {
        self.inputID = inputID
        self.catalog = catalog
        self.dependencies = dependencies
        self.allItems = items
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        let selected = try filter.validatedSelection(preferences: preferences)
        try Self.validate(items)
        let schedules: OmniPlanSchedules
        if let catalog {
            try catalog.validate(items: items)
            schedules = try OmniPlanSchedules(validated: catalog, items: items)
        } else {
            schedules = .init()
        }

        let work = try preferences.workScope.resolve(catalog: catalog)
        let customer = try filter.customerResolution(in: catalog, work: work)
        var parents = [String: String]()
        if preferences.group == .tag, !selected.isEmpty, !preferences.collapsed.isEmpty {
            parents = try PlanTagTree.scoped(items, catalog: catalog, customer: customer, work: work).parent
        }
        let pending = try items.filter { item in
            try Task.checkCancellation()
            guard !item.missing, item.status == .todo || item.status == .doing,
                  work.includes(item), customer?.includes(item) ?? true,
                  filter.source == nil || filter.source == item.origin else { return false }
            return PlanProjection.matchesGroup(item, preferences: preferences, selected: selected, tagParents: parents)
        }

        // Do not consult capacity's unfiltered allItems for display titles.
        hierarchy = try PlannerListHierarchy(items: pending, catalog: catalog)
        let paths = try Self.paths(for: pending, snapshot: items, catalog: catalog)
        rows = try pending.map { item in
            try Task.checkCancellation()
            let schedule = schedules[item] ?? item.planned.map {
                OmniPlanSchedule.own(day: $0, external: nil, instant: nil)
            }
            let path = item.project.flatMap { paths[$0.id] } ?? PlanGroup.project.unassigned
            return Row(item: item, schedule: schedule, path: path)
        }
        label = Summary.label(source: filter.source, customer: customer, work: work,
                              group: preferences.group, selected: selected)
        PlanArchivePolicy.log.debug("Workload scope resolved, items=\(items.count), pending=\(pending.count), groups=\(selected.count)")
    }

    static func validate(_ items: [PlanItem]) throws {
        var ids = Set<UUID>(), remote = Set<String>()
        for item in items {
            try Task.checkCancellation()
            try item.validate()
            guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            if let id = item.remoteID, !remote.insert(id).inserted { throw PlanArchivePolicy.invalidSync }
        }
        try WeekIdentities.validate(items)
    }

    /// Local and Markdown items can retain a former project name. Use the
    /// directory by ID, falling back to live cached tasks for older archives.
    /// Only projects in the result participate in same-name numbering.
    static func paths(for pending: [PlanItem], snapshot: [PlanItem],
                      catalog: OmniCatalog?) throws -> [String: String] {
        var current = [String: PlanFacet]()
        if pending.contains(where: { $0.origin != .omniFocus && $0.project != nil }) {
            if let catalog {
                for project in try catalog.projectFacets() {
                    try Task.checkCancellation()
                    current[project.id] = project
                }
            } else {
                for item in snapshot where item.origin == .omniFocus && !item.missing {
                    try Task.checkCancellation()
                    guard let project = item.project else { continue }
                    if let previous = current.updateValue(project, forKey: project.id), previous != project {
                        throw PlanPolicy.invalid
                    }
                }
            }
        }
        // Many pending tasks can share a long path. Format each project once.
        var visible = [String: PlanFacet]()
        for item in pending {
            try Task.checkCancellation()
            guard let saved = item.project else { continue }
            let project = current[saved.id] ?? saved
            if let previous = visible.updateValue(project, forKey: saved.id), previous != project {
                throw PlanPolicy.invalid
            }
        }
        let labels = try PlanProjectLabels(projects: Array(visible.values), display: .full)
        return try visible.mapValues { project in
            try Task.checkCancellation()
            return labels.fullLabel(for: project)
        }
    }

    private enum Summary {
        typealias Format = PlanReport.Format

        static func label(source: PlanOrigin?, customer: OmniFolderIndex.Resolution?,
                          work: PlanWorkScope.Resolution, group: PlanGroup, selected: Set<String>) -> String {
            var parts = [customer?.sources.label ?? source?.label ?? Format.scope]
            if work.active { parts.append(Format.workScope) }
            if let customer { parts.append(Format.customer + Format.space + customer.label) }
            if selected.isEmpty {
                parts.append(Format.all + group.label)
            } else if selected == [PlanProjection.unassigned] {
                parts.append(group.unassigned)
            } else {
                parts.append("已选 \(selected.count) 个\(group.label)")
            }
            return parts.joined(separator: Format.separator)
        }
    }
}
