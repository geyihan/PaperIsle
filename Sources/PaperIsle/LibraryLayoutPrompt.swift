import SwiftUI
import IsleCore
import OSLog

enum LibraryLayoutPrompt {
    static let upgrade = "按目录整理磁盘文件"
    static let upgradeMenu = upgrade + "…"
    static let upgraded = "已按知识库目录整理 Markdown 和配图"
    static let legacyHint = "此库仍使用旧版存储。要让访达显示相同的目录层级，可在知识库菜单选择「\(upgradeMenu)」。"
    static let moveHint = "访达中的文档位置会同步更新。有正文配图时，可选择是否一起移动。"
    static let saveHint = "Markdown 按目录保存，正文配图默认放在文档同名的 .assets 文件夹中。"
    static let versionNotice = "整理后的知识库需使用纸屿 0.57.0 或更高版本打开。"
    static let cancelledMove = "已取消操作，文档和图片位置未更改"
    static let cancelledSave = "已取消保存，编辑内容已保留"

    private enum Dialog {
        static let escape = "\u{1B}"
        static let cancel = "取消"
        static let move = "随文档移动"
        static let keep = "图片留在原处"
        static let title = "图片随文档一起移动吗？"
        static let detail = "两种方式都会更新 Markdown 中的相对路径。图片留在原处时，分享文档还需包含原图片目录。"
        static let current = "原图片目录"
        static let proposed = "随文档移动后"
        static let width: CGFloat = 394
        static let singleHeight: CGFloat = 100
        static let batchHeight: CGFloat = 196
        static let gap: CGFloat = 6
        static let single = 1
    }

    struct Cancelled: Error {}

    enum Change: Sendable {
        case save(IsleCore.Document, removing: Set<UUID>)
        case organize(LibraryChange)

        // Use the writer's path calculation. A previous "keep" may have left
        // images in a folder now unrelated to the document's current title.
        private func preview(in library: Library) throws -> [ImageMovePreview] {
            switch self {
            case let .save(document, removing):
                return try LibraryStore.imageMoves(document, in: library, removing: removing)
            case let .organize(change):
                return try LibraryStore.imageMoves(change, in: library)
            }
        }

        @MainActor
        func decision(in library: Library,
                      present: (([ImageMovePreview]) -> NSApplication.ModalResponse)? = nil) async throws -> ImageMovePolicy {
            try Task.checkCancellation()
            guard library.hierarchical else { return .move }
            let moves = try await Task.detached(priority: .userInitiated) { try preview(in: library) }.value
            try Task.checkCancellation()
            guard !moves.isEmpty else { return .move }
            let response = present?(moves) ?? showMove(moves, in: library)
            try Task.checkCancellation()
            switch response {
            case .alertFirstButtonReturn:
                Desktop.log.info("Image relocation approved, paths: \(moves.count, privacy: .public)")
                return .move
            case .alertSecondButtonReturn:
                Desktop.log.info("Retaining image locations, paths: \(moves.count, privacy: .public)")
                return .keep
            default:
                Desktop.log.info("Cancelled before image relocation")
                throw Cancelled()
            }
        }
    }

    @MainActor
    static func confirmUpgrade(_ library: Library) -> Bool {
        let alert = NSAlert()
        alert.messageText = "按目录整理「\(library.name)」的磁盘文件吗？"
        alert.informativeText = """
        将在 Wiki 中按现有层级整理 \(library.folders.count) 个文件夹和 \(library.documents.count) 篇文档。正文配图会存入同名 .assets 文件夹，并更新 Markdown 相对路径。

        纸屿会保留原件和校验记录，另占磁盘空间。请在纸屿中编辑库内文件，外部改动会导致校验失败。

        \(versionNotice) 其他软件中指向旧文件的链接可能失效。
        """
        alert.addButton(withTitle: upgrade)
        alert.addButton(withTitle: Dialog.cancel).keyEquivalent = Dialog.escape
        return alert.runModal() == .alertFirstButtonReturn
    }

    @MainActor
    private static func showMove(_ moves: [ImageMovePreview], in library: Library) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = Dialog.title
        alert.informativeText = "「\(library.name)」\n" + Dialog.detail
        let paths = NSHostingView(rootView: ScrollView {
            LazyVStack(alignment: .leading, spacing: Dialog.gap) {
                ForEach(moves.indices, id: \.self) { index in
                    if index != moves.startIndex { Divider() }
                    Text(Dialog.current).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: moves[index].original)
                    Text(Dialog.proposed).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: moves[index].destination)
                }
            }
            .textSelection(.enabled)
            .padding(.horizontal, Dialog.gap)
        }
        .frame(width: Dialog.width, height: moves.count == Dialog.single ? Dialog.singleHeight : Dialog.batchHeight))
        paths.setFrameSize(paths.fittingSize)
        alert.accessoryView = paths
        alert.addButton(withTitle: Dialog.move)
        alert.addButton(withTitle: Dialog.keep)
        alert.addButton(withTitle: Dialog.cancel).keyEquivalent = Dialog.escape
        return alert.runModal()
    }
}
