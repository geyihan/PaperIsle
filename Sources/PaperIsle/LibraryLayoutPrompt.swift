import SwiftUI
import IsleCore
import IsleStorage
import OSLog

enum LibraryLayoutPrompt {
    static let nativeOption = "以 Markdown 文件为准（实验性）"
    static let nativeHint = "新笔记会写入文档标识和标签，文件夹会创建隐藏标识。外部编辑后自动刷新，新增文件需确认身份。仅新版纸屿支持，请勿在两台设备同时写入。"
    static let identityMenu = "确认外部文件身份"
    static let identitySaved = "已确认身份并刷新知识库"
    static let unresolved = "有手工关联失去目标，未按同名文件自动重连"

    private enum Identity {
        static let create = "写入新标识"
        static let restore = "恢复原标识"
        static let placeholder = "原文档 UUID"
        static let folder = "将在此目录写入新的隐藏标识。目录授权需重新确认。"
        static let article = "写入新标识会把它视为独立文档。仅在确认是原文档时填写旧标识，原有历史和关联可能随之恢复。"
        static let missing = "库中缺失的关联目标"
        static let matches = "下拉列表中的候选来自刷新前同位置或正文相同的文档，仅供核对。"
        static let invalid = Problem("原文档标识须为完整的 UUID。")
        static let previewCount = 4
        static let height: CGFloat = 24
        static let separator = "\n"
    }

    @MainActor static func confirmIdentity(_ path: String, document: Bool, missing: Set<UUID>, candidates: [UUID]) throws
        -> (confirmed: Bool, previous: UUID?) {
        let alert = NSAlert()
        alert.messageText = identityMenu
        var lines = [path, document ? Identity.article : Identity.folder]
        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: Dialog.width, height: Identity.height))
        if document {
            field.placeholderString = Identity.placeholder
            if !candidates.isEmpty {
                field.addItems(withObjectValues: candidates.map(\.uuidString))
                lines.append(Identity.matches)
            }
            alert.accessoryView = field
            if !missing.isEmpty {
                lines.append(Identity.missing)
                lines += missing.map(\.uuidString).sorted().prefix(Identity.previewCount)
            }
        }
        alert.informativeText = lines.joined(separator: Identity.separator)
        alert.addButton(withTitle: Identity.create)
        alert.addButton(withTitle: Dialog.cancel).keyEquivalent = Dialog.escape
        if document { alert.addButton(withTitle: Identity.restore) }
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            guard field.stringValue.clean.isEmpty else { throw Identity.invalid }
            return (true, nil)
        case .alertThirdButtonReturn where document:
            guard let id = UUID(uuidString: field.stringValue.clean) else { throw Identity.invalid }
            return (true, id)
        default: return (false, nil)
        }
    }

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
