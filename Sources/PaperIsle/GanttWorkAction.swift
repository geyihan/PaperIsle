import Foundation
import IsleCore

enum GanttWorkAction: String, Sendable {
    case project = "从工作范围排除项目…"
    case folder = "排除所属文件夹…"
    case preview = "查看排除影响…"

    static let confirm = "排除所属文件夹？", review = "预览影响"
    static let included = Problem("此文件夹已被明确纳入。请在「工作范围」核对纳入和排除规则。")

    static func warning(_ folder: OmniCatalog.Folder) -> String {
        "「\(folder.name)」（ID \(folder.id)）下所有项目、子文件夹和今后新增的项目都会从本机工作范围排除。请核对预览后再确认应用。"
    }

    /// A chooser bucket can be outside the visible selection. Only a real
    /// project row in this exact listing can initiate an exclusion.
    func proposal(for id: String, in listing: GanttListing,
                  initial: PlanWorkScope) throws -> (draft: PlanWorkScope, confirmFolder: String?) {
        guard GanttVisibility.canHide(id) else { throw PlanWorkScope.invalid }
        try initial.validate()
        for line in listing.lines {
            guard case .project(let project, _) = line, project.id == id else { continue }
            var draft = initial
            switch self {
            case .project, .preview:
                draft.excludedProjects.insert(id)
            case .folder:
                guard let folder = project.folderID else { throw PlanWorkScope.unavailable }
                // Removing a final include would admit every unrelated folder.
                guard !draft.includedFolders.contains(folder) else { throw Self.included }
                draft.excludedFolders.insert(folder)
            }
            try draft.validate()
            guard draft != initial else { throw PlanWorkScope.stale }
            return (draft, self == .folder ? project.folderID : nil)
        }
        throw PlanWorkScope.stale
    }
}
