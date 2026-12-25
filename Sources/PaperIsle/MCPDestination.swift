import SwiftUI
import IsleCore
import IsleStorage

/// Advisory only. The MCP service independently rechecks each request against the saved library.
enum MCPDestination: Equatable, Sendable {
    enum Placement: Equatable, Sendable {
        case document
        case imports([[String]])
        case movingFolder(UUID)
    }

    case checking, unavailable, notGranted
    case readable(imagePreviews: Bool), partialFolder(imagePreviews: Bool)
    case partialImport(readable: Int, selected: Int, imagePreviews: Bool)

    static func preview(in library: Library, folderID: UUID?, placement: Placement = .document,
                        grants: () throws -> [MCPAccess.Grant] = MCPAccess.grants) -> Self {
        do {
            try Task.checkCancellation()
            _ = try MCPAccess.direct(library.root)
            if let folderID, !library.folders.contains(where: { $0.id == folderID }) { return .unavailable }
            let matching = try grants().filter { $0.matches(library) }
            guard !matching.isEmpty else { return .notGranted }
            let targets: [UUID?]
            var projected = library.folders
            switch placement {
            case .document:
                targets = [folderID]
            case .imports(let paths):
                guard !paths.isEmpty else { return .unavailable }
                // Existing folders can be reused several levels below the chosen parent.
                let plan = try Organization.importDestinations(paths, below: folderID, in: library.folders)
                projected = plan.folders
                targets = plan.targets
            case .movingFolder(let id):
                // An explicit grant follows its folder UUID even when moved outside its old parent.
                let subtree = library.descendantIDs(of: id)
                guard let index = projected.firstIndex(where: { $0.id == id }),
                      folderID.map(subtree.contains) != true else { return .unavailable }
                projected[index].parentID = folderID
                targets = subtree.map { $0 }
            }
            // Validate each client's complete scope before merging. An import index
            // identifies one input, even when two inputs land in the same folder.
            var reached = Set<Int>()
            var images = false
            var invalid = false
            for grant in matching {
                try Task.checkCancellation()
                let scope: Set<UUID>?
                do {
                    scope = try MCPAccess.visibleFolders(grant.folderIDs, in: projected)
                } catch {
                    try Task.checkCancellation()
                    invalid = true
                    continue
                }
                for (index, target) in targets.enumerated() {
                    if let scope, target.map(scope.contains) != true { continue }
                    reached.insert(index)
                    images = images || grant.imagePreviews
                }
            }
            guard !reached.isEmpty else { return invalid ? .unavailable : .notGranted }
            if reached.count == targets.count { return .readable(imagePreviews: images) }
            if case .movingFolder = placement { return .partialFolder(imagePreviews: images) }
            return .partialImport(readable: reached.count, selected: targets.count, imagePreviews: images)
        } catch {
            return .unavailable
        }
    }

    var title: String {
        switch self {
        case .checking: return "检查 MCP…"
        case .unavailable: return "MCP 无法确认"
        case .notGranted: return "MCP 未授权"
        case .readable(let previews): return previews ? "MCP 可读图文" : "MCP 可读文字"
        case .partialFolder(let previews): return previews ? "MCP 部分子目录可读图文" : "MCP 部分子目录可读文字"
        case .partialImport(let readable, let selected, let previews):
            let visibility = previews ? "MCP 可读图文" : "MCP 可读文字"
            return "\(visibility) · \(readable) / \(selected) 份"
        }
    }

    var help: String {
        switch self {
        case .checking: return "正在核对本机 MCP 授权。"
        case .unavailable: return "暂时无法核实目标位置的 MCP 授权。可在「MCP 访问」中检查。"
        case .notGranted: return "按当前授权，MCP 客户端不能读取写入此位置的文档。"
        case .readable(let previews):
            return "每个目标位置都至少有一个已授权的 MCP 客户端可读取正文、标签、属性、附件名和可提取的原文。" + Self.previewHelp(previews)
        case .partialFolder(let previews):
            return "部分子目录单独授权，移动后这些目录及其下级仍至少有一个 MCP 客户端可读取。" + Self.previewHelp(previews)
        case .partialImport(_, _, let previews):
            return "按实际目标位置统计，包含保留的子目录。至少一个客户端可读的资料各计一次，重复内容仍会跳过。" + Self.previewHelp(previews)
        }
    }

    private static func previewHelp(_ enabled: Bool) -> String {
        enabled ? "至少一个客户端还可在其授权范围内读取本次涉及的图片预览，并可能将其发送给模型。" : "图片预览未授权。"
    }

    var symbol: String {
        switch self {
        case .checking: return "clock"
        case .unavailable: return "exclamationmark.triangle"
        case .notGranted: return "eye.slash"
        case .readable, .partialFolder, .partialImport: return "eye"
        }
    }
}

struct MCPDestinationNotice: View {
    // Hover only identifies the drop target. An independently authorized
    // branch can retain its own grant even when dragged to a private parent.
    private enum Hover {
        static let prefix = "目标 · "
        static let detail = "这里只显示目标位置的授权。单独授权的文件夹移动后仍保留授权。"
    }

    private struct Request: Equatable {
        let library: UUID
        let root: URL
        let revision: UUID
        let folder: UUID?
        let placement: MCPDestination.Placement
        let active: Bool
        let permissionChange: UUID?
    }

    let library: Library
    let folderID: UUID?
    var placement: MCPDestination.Placement = .document
    var dropTarget = false
    @Environment(\.scenePhase) private var phase
    @UIState private var response: (request: Request, status: MCPDestination)?
    @UIState private var permissionChange: UUID?

    var body: some View {
        let request = Request(library: library.id, root: library.root, revision: library.revision,
                              folder: folderID, placement: placement, active: phase == .active,
                              permissionChange: permissionChange)
        let status = response.flatMap { $0.request == request ? $0.status : nil } ?? .checking
        let hint = dropTarget ? Hover.detail + status.help : status.help
        Label((dropTarget ? Hover.prefix : "") + status.title, systemImage: status.symbol)
            .font(.caption).fixedSize()
            .foregroundStyle(status == .notGranted || status == .checking ? Ink.secondary : Ink.accent)
            .help(hint).accessibilityHint(hint)
            .onReceive(NotificationCenter.default.publisher(for: MCPPermission.didChange)) { _ in
                permissionChange = UUID()
            }
            .task(id: request) {
                let job = Task.detached(priority: .userInitiated) { [library, folderID, placement] in
                    MCPDestination.preview(in: library, folderID: folderID, placement: placement)
                }
                let value = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
                if !Task.isCancelled { response = (request, value) }
            }
    }
}
