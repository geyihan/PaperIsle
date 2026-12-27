import Foundation
import IsleCore

/// Shared by creation, adoption and review. A nil selection is the unfiltered
/// branch, never a substitute for a vanished or unauthorized customer.
struct MeetingTaskScope: Sendable {
    let directory: OmniFolderIndex?
    let customerID: String?
    let projectIDs: Set<String>
    let activeProjectIDs: Set<String>
    let allowsUnassigned: Bool
    private let parents: [String: String]
    private let roots: [String: String]
    private let catalog: OmniCatalog?

    init(catalog: OmniCatalog?, work: PlanWorkScope, customerID: String? = nil) throws {
        let resolved = try work.resolve(catalog: catalog)
        guard !resolved.unavailable else { throw PlanWorkScope.unavailable }
        self.catalog = catalog
        self.customerID = customerID
        allowsUnassigned = customerID == nil && resolved.allowsProject(nil)
        guard let catalog else {
            guard customerID == nil else { throw OmniFolderIndex.unavailable }
            directory = nil
            projectIDs = []
            activeProjectIDs = []
            parents = [:]
            roots = [:]
            return
        }
        let index = try OmniFolderIndex(catalog: catalog, work: resolved)
        directory = index
        let ids: Set<String>
        if let customerID {
            guard let branch = try index.projectIDs(in: customerID) else { throw OmniFolderIndex.unavailable }
            ids = branch
        } else {
            ids = Set(index.projectNames.keys)
        }
        var active = Set<String>(), folders = [String: String](), assignments = [String: String]()
        for folder in catalog.folders { folders[folder.id] = folder.parentID }
        for project in catalog.projects where ids.contains(project.id) {
            try Task.checkCancellation()
            assignments[project.id] = project.folderID
            if project.status == .active, project.revisionDate != nil {
                active.insert(project.id)
            }
        }
        projectIDs = ids
        activeProjectIDs = active
        parents = folders
        roots = assignments
    }

    func allows(_ projectID: String?) -> Bool {
        projectID.map(projectIDs.contains) ?? allowsUnassigned
    }

    /// Ordered from the immediate parent out. Persist identifiers only.
    func folderPath(for projectID: String?) throws -> [String]? {
        guard allows(projectID) else { throw PlanWorkScope.outside }
        guard let projectID else { return nil }
        var cursor = roots[projectID], path = [String]()
        while let folder = cursor {
            guard path.count < PlanPolicy.maxDepth, !path.contains(folder) else { throw OmniSafety.stale }
            path.append(folder)
            cursor = parents[folder]
        }
        return path
    }

    func includes(_ item: PlanItem) -> Bool {
        guard !item.missing, allows(item.project?.id) else { return false }
        if item.origin == .local { return true }
        guard let catalog, let id = item.remoteID else { return false }
        return ExistingTaskLink.isCurrent(id, catalog: catalog)
    }
}
