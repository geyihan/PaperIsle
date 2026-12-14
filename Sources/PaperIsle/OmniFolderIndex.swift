import Foundation
import IsleCore

enum OmniFolderDestination { case calendar, gantt, today, report }

/// Store the branch itself, never a frozen list of descendants. A project and
/// tag narrow the branch. They cannot bring back an item outside it.
struct OmniCustomerScope: Codable, Hashable, Sendable {
    var folderID: String
    var projectID: String?
    var tagID: String?

    func validate() throws {
        guard TaskLinkPolicy.validID(folderID),
              projectID.map(TaskLinkPolicy.validID) ?? true,
              tagID.map(TaskLinkPolicy.validID) ?? true else { throw PlanPolicy.invalid }
    }
}

/// Only the validated remote directory defines membership. Display names and
/// path separators are never parsed back into IDs.
struct OmniFolderIndex: Sendable {
    static let unavailable = Problem("文件夹、项目或标签已失效，或项目已移出所选文件夹。请重新选择或清除筛选。")
    static let labelLimit = PlanReport.Format.maxPath * 3 + PlanPolicy.maxFacet

    struct Resolution: Sendable {
        let label: String
        let projectIDs: Set<String>
        let tagID: String?

        func includes(_ item: PlanItem) -> Bool {
            guard item.origin == .omniFocus, !item.missing,
                  let project = item.project, projectIDs.contains(project.id) else { return false }
            return tagID.map { id in item.tags.contains { $0.id == id } } ?? true
        }
    }

    let folders: [PlanFacet]
    let projects: [PlanFacet]
    let tags: [PlanFacet]
    let folderNames: [String: String]
    let projectNames: [String: String]
    let tagNames: [String: String]
    private let children: [String: [String]]
    private let assignments: [String: [String]]

    init(catalog: OmniCatalog) throws {
        try Task.checkCancellation()
        let directory = try catalog.directoryFacets(includeFolders: true)
        folders = directory.folders
        projects = directory.projects
        tags = catalog.tags ?? []
        _ = try OmniCatalog.tagPaths(tags)
        func labels(_ facets: [PlanFacet]) throws -> [String: String] {
            let display = try PlanProjectLabels(projects: facets, display: .full)
            return Dictionary(uniqueKeysWithValues: facets.map { ($0.id, display.fullLabel(for: $0)) })
        }
        folderNames = try labels(folders)
        projectNames = try labels(projects)
        tagNames = try labels(tags)
        var branches = [String: [String]](), members = [String: [String]]()
        for folder in catalog.folders {
            if let parent = folder.parentID { branches[parent, default: []].append(folder.id) }
        }
        for project in catalog.projects {
            if let folder = project.folderID { members[folder, default: []].append(project.id) }
        }
        children = branches
        assignments = members
    }

    func label(for folderID: String) -> String? { folderNames[folderID] }
    func tagLabel(_ id: String) -> String? { tagNames[id] }

    /// nil means the selection is stale. An existing empty folder returns an
    /// empty set, including when it used to contain projects.
    func projectIDs(in folderID: String) throws -> Set<String>? {
        guard TaskLinkPolicy.validID(folderID) else { throw PlanPolicy.invalid }
        guard folderNames[folderID] != nil else { return nil }
        var queue = [folderID], ids = Set<String>()
        while let current = queue.popLast() {
            try Task.checkCancellation()
            if let direct = assignments[current] { ids.formUnion(direct) }
            if let nested = children[current] { queue.append(contentsOf: nested) }
        }
        return ids
    }

    func resolve(_ scope: OmniCustomerScope) throws -> Resolution? {
        try scope.validate()
        guard let folder = label(for: scope.folderID),
              var ids = try projectIDs(in: scope.folderID) else { return nil }
        var parts = [folder]
        if let key = scope.projectID {
            guard ids.contains(key), let project = projectNames[key] else { return nil }
            ids = [key]
            parts.append(PlanGroup.project.label + PlanReport.Format.space + project)
        }
        if let key = scope.tagID {
            guard let tag = tagNames[key] else { return nil }
            parts.append(PlanGroup.tag.label + PlanReport.Format.space + tag)
        }
        return Resolution(label: parts.joined(separator: PlanReport.Format.separator),
                          projectIDs: ids, tagID: scope.tagID)
    }
}

extension PlanFilter {
    mutating func setCustomer(_ scope: OmniCustomerScope?) {
        customer = scope
        source = scope == nil ? nil : .omniFocus
        selected.removeAll()
    }
}

extension OmniTodayIndex.Filter {
    init(customer: OmniCustomerScope?) {
        self.init(project: customer?.projectID.map(OmniTodayIndex.Project.project) ?? .all,
                  tag: customer?.tagID.map(OmniTodayIndex.Tag.tag) ?? .all, folderID: customer?.folderID)
    }
}
