import Foundation
import IsleCore
import OSLog

enum OmniSafety {
    static let uncertainTime = Problem("重复任务的历史实例与本机工时或进展无法唯一匹配。已保留上次同步，请先核对历史实例和记录。")
    static let stale = Problem("项目、权限或任务状态已变化，请同步后重新核对。")
    static let unknown = Problem("外部操作尚未核实，请先手动同步并核对结果，避免重复操作。")
    // Compare every ancestor, including the root. Checking only the immediate
    // parent would allow a branch to leave the approved scope during a dialog.
    static func ancestry(_ id: String, in catalog: OmniCatalog, scope: PlanWorkScope) throws -> [String] {
        guard let project = catalog.projects.first(where: { $0.id == id }),
              try scope.resolve(catalog: catalog).allowsProject(id) else { throw stale }
        var path = [String]()
        var cursor = project.folderID
        while let key = cursor {
            guard path.count < PlanPolicy.maxDepth, TaskLinkPolicy.validID(key),
                  !path.contains(key), let folder = catalog.folders.first(where: { $0.id == key })
            else { throw stale }
            path.append(key)
            cursor = folder.parentID
        }
        return path
    }

    static let checkPath = #"""
    function samePath(project, ids) {
        if (!Array.isArray(ids) || ids.length > \#(PlanPolicy.maxDepth)) return false
        let folder = project.parentFolder
        for (const id of ids) {
            if (!folder || key(folder) !== id) return false
            folder = folder.parent
        }
        return folder === null
    }
    """#

    // The whole-minute projection stays nil until the first full minute.
    // Both precise sessions and legacy totals belong to the original occurrence.
    static func hasRecordedTime(_ item: PlanItem) -> Bool {
        item.workLog != nil || item.actualMinutes != nil
    }

    static func checkAmbiguousTime(_ item: PlanItem) throws {
        guard !hasRecordedTime(item), item.progressLog == nil else {
            OmniWritePolicy.log.error("Ambiguous occurrence with time or progress, merge stopped")
            throw uncertainTime
        }
    }

    static func check(_ project: OmniCatalog.Project, catalog: OmniCatalog,
                      scope: PlanWorkScope) throws {
        guard TaskLinkPolicy.validID(project.id), project.revisionDate != nil,
              project.status == .active || project.status == .onHold,
              catalog.projects.first(where: { $0.id == project.id }) == project,
              try scope.resolve(catalog: catalog).allowsProject(project.id) else { throw stale }
    }
}

/// Durable stages are observations, never instructions to replay a write.
enum AwaitPhase: String, Codable, Sendable {
    case creating, identified, created, completing, linking
    func permits(_ next: Self) -> Bool {
        switch (self, next) {
        case (.creating, .identified), (.identified, .created), (.created, .completing),
             (.completing, .linking): true
        default: false
        }
    }
}
