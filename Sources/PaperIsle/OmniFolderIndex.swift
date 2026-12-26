import Foundation
import IsleCore

enum OmniFolderDestination { case calendar, gantt, today, report, workWeek, period }

/// Folder membership always comes from the current directory. This choice
/// controls which records may participate, never where an edit will be saved.
enum CustomerSources: String, Codable, CaseIterable, Identifiable, Sendable {
    case omni, all
    var id: Self { self }
    var label: String { self == .all ? PlanReport.Format.scope : PlanOrigin.omniFocus.label }
    var planOrigin: PlanOrigin? { self == .omni ? .omniFocus : nil }
    func includes(_ origin: PlanOrigin) -> Bool { self == .all || origin == .omniFocus }
}

/// Store the branch itself, never a frozen list of descendants. A project and
/// tag narrow the branch. They cannot bring back an item outside it.
struct OmniCustomerScope: Codable, Hashable, Sendable {
    var folderID: String
    var projectID: String?
    var tagID: String?
    var sources: CustomerSources = .omni

    func validate() throws {
        guard TaskLinkPolicy.validID(folderID),
              projectID.map(TaskLinkPolicy.validID) ?? true,
              tagID.map(TaskLinkPolicy.validID) ?? true else { throw PlanPolicy.invalid }
    }
}

extension OmniCustomerScope {
    private enum CodingKeys: CodingKey { case folderID, projectID, tagID, sources }

    init(from decoder: Decoder) throws {
        let input = try decoder.container(keyedBy: CodingKeys.self)
        folderID = try input.decode(String.self, forKey: .folderID)
        projectID = try input.decodeIfPresent(String.self, forKey: .projectID)
        tagID = try input.decodeIfPresent(String.self, forKey: .tagID)
        // Older saved filters lack this key. Malformed or unknown values
        // must never silently broaden access.
        sources = input.contains(.sources) ? try input.decode(CustomerSources.self, forKey: .sources) : .omni
        try validate()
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
        let sources: CustomerSources

        func includes(_ item: PlanItem) -> Bool {
            guard sources.includes(item.origin), !item.missing,
                  let project = item.project, projectIDs.contains(project.id) else { return false }
            return tagID.map { id in item.tags.contains { $0.id == id } } ?? true
        }

        // A renamed directory tag can update a visible label or branch,
        // but an unrelated tag must never enter the customer's shortcuts.
        func currentTags(in catalog: OmniCatalog?, for scoped: [PlanItem]) throws -> [PlanFacet] {
            guard sources == .all, let tags = catalog?.tags else { return [] }
            var present = Set<String>()
            for item in scoped {
                try Task.checkCancellation()
                for tag in item.tags { present.insert(tag.id) }
            }
            return tags.filter { present.contains($0.id) }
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

    init(catalog: OmniCatalog, work: PlanWorkScope.Resolution? = nil) throws {
        try Task.checkCancellation()
        let directory = try catalog.directoryFacets(includeFolders: true)
        // Validate the complete tree before deriving the visible directory.
        // An excluded project must not return via a parent folder or saved view.
        if let work, work.active {
            guard !work.unavailable else { throw PlanWorkScope.unavailable }
            folders = try directory.folders.filter {
                try Task.checkCancellation()
                return work.allowsFolder($0.id)
            }
            projects = try directory.projects.filter {
                try Task.checkCancellation()
                return work.allowsProject($0.id)
            }
        } else {
            folders = directory.folders
            projects = directory.projects
        }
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
        for folder in catalog.folders where folderNames[folder.id] != nil {
            if let parent = folder.parentID { branches[parent, default: []].append(folder.id) }
        }
        for project in catalog.projects where projectNames[project.id] != nil {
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

    /// A selected descendant owns its entire branch. Stop the ancestor's
    /// walk at that boundary so each visible folder and project is visited
    /// once, regardless of the selection's iteration order.
    func reportOwners(in selected: Set<String>) throws -> [String: String] {
        guard !selected.isEmpty, selected.count <= PlanPolicy.maxPreferences,
              selected.allSatisfy({ folderNames[$0] != nil }) else { throw Self.unavailable }
        var owners = [String: String]()
        for root in selected {
            var stack = [root]
            while let folder = stack.popLast() {
                try Task.checkCancellation()
                for id in assignments[folder] ?? [] { owners[id] = root }
                for child in children[folder] ?? [] where !selected.contains(child) { stack.append(child) }
            }
        }
        return owners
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
                          projectIDs: ids, tagID: scope.tagID, sources: scope.sources)
    }
}

extension PlanFilter {
    mutating func setCustomer(_ scope: OmniCustomerScope?) {
        customer = scope
        source = scope?.sources.planOrigin
        selected.removeAll()
    }
}

extension OmniTodayIndex.Filter {
    init(customer: OmniCustomerScope?) {
        self.init(project: customer?.projectID.map(OmniTodayIndex.Project.project) ?? .all,
                  tag: customer?.tagID.map(OmniTodayIndex.Tag.tag) ?? .all, folderID: customer?.folderID,
                  sources: customer?.sources ?? .omni)
    }
}
