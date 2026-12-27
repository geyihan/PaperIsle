import Foundation
import IsleCore
import IsleStorage

/// In-memory selection only. The export uses fresh handles and never includes
/// the host catalog, project paths, customer labels, links or private notes.
struct MCPPlanProjection: Sendable {
    private static let invalid = Problem("请选择有效工作范围内的活动项目和授权内容。")
    private let names: [String: String]
    private let members: OmniFolderIndex.Resolution?
    private let items: [PlanItem]
    private let catalog: OmniCatalog
    let options: [PlanFacet]

    init(items: [PlanItem], catalog: OmniCatalog?, work: PlanWorkScope,
         customer: OmniCustomerScope?, enabled: Bool) throws {
        try Task.checkCancellation()
        guard enabled, let catalog, catalog.completionStates != nil else { throw Self.invalid }
        try catalog.validate(items: items)
        let scope = try work.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        let members: OmniFolderIndex.Resolution?
        if let customer {
            guard let selected = try OmniFolderIndex(catalog: catalog, work: scope).resolve(customer)
            else { throw OmniFolderIndex.unavailable }
            members = selected
        } else {
            members = nil
        }
        var names = [String: String]()
        for project in catalog.projects where project.status == .active && scope.allowsProject(project.id) {
            guard !TaskLinkPolicy.isOccurrenceID(project.id),
                  members?.projectIDs.contains(project.id) != false else { continue }
            names[project.id] = project.name
        }
        self.options = try catalog.projectFacets().filter { names[$0.id] != nil }
        self.names = names
        self.members = members
        self.items = items
        self.catalog = catalog
    }

    func export(projects: [String], capabilities: [MCPAccess.PlanGrant.Capability]) throws -> MCPAccess.PlanExport {
        typealias Export = MCPAccess.PlanExport
        try Task.checkCancellation()
        guard !projects.isEmpty, projects.count <= MCPAccess.PlanGrant.maxProjects,
              !capabilities.isEmpty, capabilities.count <= MCPAccess.PlanGrant.Capability.allCases.count,
              Set(capabilities).count == capabilities.count else { throw Self.invalid }
        var handles = [String: UUID]()
        for id in projects {
            guard TaskLinkPolicy.validID(id), names[id] != nil, handles[id] == nil else { throw Self.invalid }
            handles[id] = UUID()
        }
        let tasks = capabilities.contains(.tasks), review = capabilities.contains(.review)
        var rows = [Export.Row](), open = [String: Int](), completed = [String: Int]()
        if tasks || review {
            let groups = Set(catalog.parents.values)
            // A live-looking child can still belong to a discarded or historical
            // branch. The catalog already checked membership, depth and cycles.
            let discarded = Set(items.compactMap { item -> String? in
                guard item.origin == .omniFocus, !item.missing, item.status == .cancelled else { return nil }
                return item.remoteID
            })
            func currentBranch(_ id: String) -> Bool {
                var cursor: String? = id
                while let key = cursor {
                    guard !discarded.contains(key), !TaskLinkPolicy.isOccurrenceID(key),
                          catalog.completionStates?[key]?.past == false,
                          catalog.taskMeta?[key]?.availability != .dropped else { return false }
                    cursor = catalog.parents[key]
                }
                return true
            }
            for item in items {
                try Task.checkCancellation()
                guard item.origin == .omniFocus, !item.missing, item.status.countsAsWork,
                      let project = item.project?.id, let handle = handles[project],
                      let id = item.remoteID, !groups.contains(id), members?.includes(item) != false,
                      currentBranch(id) else { continue }
                let done = item.status == .done
                if review {
                    if done { completed[project, default: 0] += 1 }
                    else { open[project, default: 0] += 1 }
                }
                if tasks {
                    rows.append(.init(id: UUID(), project: handle, title: item.title, completed: done))
                }
            }
        }
        let groups = try projects.map { id -> Export.Project in
            guard let handle = handles[id], let name = names[id] else { throw Self.invalid }
            let summary = review ? Export.Summary(open: open[id, default: 0], completed: completed[id, default: 0]) : nil
            return .init(id: handle, title: name, summary: summary)
        }
        return try Export(projects: groups, tasks: rows)
    }
}
