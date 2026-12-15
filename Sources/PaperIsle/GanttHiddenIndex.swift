import Foundation
import IsleCore
import OSLog

/// Built on demand from a single snapshot. Never persist names alongside IDs.
struct GanttHiddenIndex: Sendable {
    enum Status: Equatable, Sendable {
        case current, outside, unavailable
    }

    struct Row: Identifiable, Sendable {
        let id: String
        let title: String
        let status: Status
        var inPeriod: Bool { status == .current }
        let completed: Bool
    }

    private enum Labels {
        static let unavailable = "未找到项目"
    }

    let rows: [Row]

    init(items: [PlanItem], catalog: OmniCatalog?, projects: [GanttProjection.Project],
         hidden: Set<String>) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems, projects.count <= PlanPolicy.maxItems else {
            throw PlanArchivePolicy.full
        }
        guard hidden.count <= PlanPolicy.maxPreferences else { throw GanttVisibility.full }
        guard hidden.allSatisfy(GanttVisibility.canHide) else { throw GanttVisibility.invalid }
        guard !hidden.isEmpty else {
            rows = []
            return
        }

        // Read completion from the projection before manual and automatic
        // hiding. Its display titles can contain same-name ordinals.
        var current = [String: Bool]()
        for project in projects {
            try Task.checkCancellation()
            guard GanttVisibility.canHide(project.id)
                    || project.id == GanttProjection.unassignedKey(for: .local)
                    || project.id == GanttProjection.unassignedKey(for: .omniFocus),
                  current.updateValue(project.allCompleted, forKey: project.id) == nil else {
                throw PlanPolicy.invalid
            }
        }

        // Resolve local paths first. A live sync row takes precedence in legacy
        // snapshots. The current directory wins even for an empty project.
        var names = [String: String]()
        for item in items {
            try Task.checkCancellation()
            guard !item.missing, item.status.countsAsWork, let facet = item.project else { continue }
            guard TaskLinkPolicy.validID(facet.id) else { throw PlanPolicy.invalid }
            guard hidden.contains(facet.id) else { continue }
            try facet.validate()
            if item.origin == .omniFocus || names[facet.id] == nil {
                names[facet.id] = facet.fullName
            }
        }
        if let catalog {
            for facet in try catalog.projectFacets() where hidden.contains(facet.id) {
                try Task.checkCancellation()
                names[facet.id] = facet.fullName
            }
        }

        var result = [Row]()
        for id in hidden {
            try Task.checkCancellation()
            let title = names[id]
            let completed = current[id]
            let status: Status = title == nil ? .unavailable : (completed == nil ? .outside : .current)
            result.append(Row(id: id, title: title ?? Labels.unavailable, status: status,
                              completed: status == .current && completed == true))
        }
        try result.sort {
            try Task.checkCancellation()
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
        PlanArchivePolicy.log.debug("Gantt hidden index resolved, projects=\(result.count)")
        rows = result
    }

    func search(_ query: String) throws -> [Row] {
        try Task.checkCancellation()
        guard PlanChoiceLayout.valid(query) else { throw Problem(PlanChoiceLayout.invalidSearch) }
        let term = query.clean
        guard !term.isEmpty else { return rows }
        return try rows.filter {
            try Task.checkCancellation()
            return $0.title.localizedCaseInsensitiveContains(term) || $0.id.localizedCaseInsensitiveContains(term)
        }
    }
}
