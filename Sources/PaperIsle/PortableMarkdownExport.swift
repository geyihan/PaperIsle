import AppKit
import IsleCore
import IsleStorage
import OSLog

enum PortableMarkdownUI {
    static let menu = "导出 Markdown 和图片…"
    static let choose = "导出到这里"
    static let done = "已导出 Markdown 和引用的图片"
    static let hint = "导出已保存的正文和独立成行的本库配图。仅有附件时请使用「分享文档」。"
    static let stale = Problem("文章或所在的知识库已变化，请刷新后再导出。")
    static func message(_ name: String) -> String {
        "将在所选目录下新建「\(name)」。仅导出已保存的正文和独立成行的本库配图，其他资料不随附。同名目录不会被覆盖。"
    }
}

extension Workspace {
    private func exportableArticle(_ source: Entry, preview: FolderPreview?) throws -> Entry {
        guard panel == nil, !inProgress, let shelf = shelves.first(where: { $0.id == source.library.id }),
              let item = FolderBrowsePolicy.current(source, in: shelf, scope: .place(shelf.id, source.doc.folderID)),
              preview == nil || folderArticle(item, preview: preview) != nil else { throw PortableMarkdownUI.stale }
        return item
    }

    func exportPortableMarkdown(_ entry: Entry, preview: FolderPreview?) {
        do {
            let item = try exportableArticle(entry, preview: preview)
            let export = try PortableMarkdown(item.doc, in: item.library)
            guard let parent = FilePanels.directory(PortableMarkdownUI.message(export.name), action: PortableMarkdownUI.choose)
            else { return }
            _ = try exportableArticle(item, preview: preview)
            let protected = shelves.map(\.library.root) + [Desktop.home]
            inProgress = true
            Task {
                defer { inProgress = false }
                do {
                    let output = try await Task.detached(priority: .userInitiated) {
                        try export.export(to: parent, excluding: protected)
                    }.value
                    notify(PortableMarkdownUI.done)
                    NSWorkspace.shared.activateFileViewerSelecting([output])
                } catch { report(error) }
            }
        } catch { report(error) }
    }
}
