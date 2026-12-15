import Foundation
import IsleCore

/// Independent of calendar selection, customer filters and Gantt visibility.
/// IDs are resolved against the latest complete directory for each revision.
struct PlanWorkScope: Equatable, Sendable {
    static let invalid = Problem("工作范围包含无效或重复的标识，或同时纳入和排除了同一文件夹。")
    static let full = Problem("每类工作范围最多可选择 \(PlanPolicy.maxPreferences) 项。")
    static let unavailable = Problem("工作范围中的文件夹不可用。请检查 OmniFocus 扩展及同步目录，或在「工作范围」移除失效的条件。")
    static let stale = Problem("计划、工作范围、甘特图或当前周次已变化，请重新打开工作范围核对。")
    static let outside = Problem("所选项目不在工作范围内，请更换项目或调整工作范围。")
    var includedFolders = Set<String>()
    var excludedFolders = Set<String>()
    var excludedProjects = Set<String>()
    var requiresCatalog: Bool { !includedFolders.isEmpty || !excludedFolders.isEmpty }
    var active: Bool { requiresCatalog || !excludedProjects.isEmpty }

    func validate() throws {
        guard max(includedFolders.count, excludedFolders.count, excludedProjects.count)
                <= PlanPolicy.maxPreferences else { throw Self.full }
        guard includedFolders.isDisjoint(with: excludedFolders),
              includedFolders.allSatisfy(TaskLinkPolicy.validID),
              excludedFolders.allSatisfy(TaskLinkPolicy.validID),
              excludedProjects.allSatisfy(GanttVisibility.canHide) else { throw Self.invalid }
    }

    struct Resolution: Sendable {
        let active: Bool
        let unavailable: Bool
        // nil means unrestricted. An empty set means the selected branches are empty.
        fileprivate let included: Set<String>?
        fileprivate let excluded: Set<String>
        fileprivate let visibleFolders: Set<String>?
        // Only the impact preview requests the nearest matching ancestor.
        fileprivate(set) var excludedByFolder = [String: String]()

        func allowsFolder(_ id: String) -> Bool {
            !unavailable && (visibleFolders?.contains(id) ?? true)
        }

        func allowsProject(_ id: String?) -> Bool {
            guard !unavailable else { return false }
            guard let id else { return included == nil }
            return !excluded.contains(id) && (included?.contains(id) ?? true)
        }

        func includes(_ item: PlanItem) -> Bool { allowsProject(item.project?.id) }
    }

    func resolve(catalog: OmniCatalog?, explain: Bool = false) throws -> Resolution {
        try Task.checkCancellation()
        try validate()
        guard requiresCatalog else {
            return Resolution(active: active, unavailable: false, included: nil,
                              excluded: excludedProjects, visibleFolders: nil)
        }
        let blocked = Resolution(active: true, unavailable: true, included: [], excluded: [], visibleFolders: [])
        guard let catalog else { return blocked }
        // Validate IDs, paths, graph depth, cycles and parent references before
        // walking ancestors. Folder and project IDs have separate namespaces.
        _ = try catalog.projectFacets()
        var folders = [String: OmniCatalog.Folder]()
        for folder in catalog.folders { folders[folder.id] = folder }
        guard includedFolders.allSatisfy({ folders[$0] != nil }),
              excludedFolders.allSatisfy({ folders[$0] != nil }) else { return blocked }

        var selected = Set<String>(), visible = Set<String>()
        var blockedBranches = [String: String]()
        for folder in catalog.folders {
            try Task.checkCancellation()
            var parent: String? = folder.id
            var include = includedFolders.isEmpty
            while let key = parent {
                if excludedFolders.contains(key) {
                    if explain { blockedBranches[folder.id] = key }
                    include = false
                    break
                }
                if includedFolders.contains(key) { include = true }
                parent = folders[key]?.parentID
            }
            guard include else { continue }
            selected.insert(folder.id)
            // Ancestors are navigation only. Do not admit their own projects.
            parent = folder.id
            while let key = parent, visible.insert(key).inserted { parent = folders[key]?.parentID }
        }
        var allowed = Set<String>(), denied = excludedProjects
        var excludedByFolder = [String: String]()
        for project in catalog.projects {
            try Task.checkCancellation()
            guard let key = project.folderID else { continue }
            if selected.contains(key) { allowed.insert(project.id) }
            else {
                denied.insert(project.id)
                if let root = blockedBranches[key] { excludedByFolder[project.id] = root }
            }
        }
        return Resolution(active: true, unavailable: false,
                          included: includedFolders.isEmpty ? nil : allowed, excluded: denied,
                          visibleFolders: visible, excludedByFolder: excludedByFolder)
    }
}

extension PlanWorkScope: Codable {
    private enum Field: String, CodingKey { case includedFolders, excludedFolders, excludedProjects }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        func ids(_ field: Field) throws -> Set<String> {
            var input = try fields.nestedUnkeyedContainer(forKey: field)
            guard (input.count ?? .zero) <= PlanPolicy.maxPreferences else { throw Self.full }
            var values = Set<String>()
            while !input.isAtEnd {
                guard values.count < PlanPolicy.maxPreferences else { throw Self.full }
                let id = try input.decode(String.self)
                guard TaskLinkPolicy.validID(id), values.insert(id).inserted else { throw Self.invalid }
            }
            return values
        }
        try self.init(includedFolders: ids(.includedFolders), excludedFolders: ids(.excludedFolders),
                      excludedProjects: ids(.excludedProjects))
        try validate()
    }

    func encode(to encoder: Encoder) throws {
        try validate()
        var fields = encoder.container(keyedBy: Field.self)
        try fields.encode(includedFolders.sorted(), forKey: .includedFolders)
        try fields.encode(excludedFolders.sorted(), forKey: .excludedFolders)
        try fields.encode(excludedProjects.sorted(), forKey: .excludedProjects)
    }
}
