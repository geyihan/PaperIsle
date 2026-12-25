import SwiftUI
import IsleCore
import OSLog
import PDFKit
import UniformTypeIdentifiers

enum WritingOutputPolicy {
    static let menu = "导出与打印"
    static let icon = "square.and.arrow.up"
    static let hint = "使用当前标题、正文及本库配图，包含尚未保存的内容。不会导出其他资料。"
    static let name = "标题"
    static let choose = hint + "请选择新文件名，不能覆盖已有文件。"
    static let done = "已导出当前文章"
    static let blank = Problem("正文为空，无法导出或打印。")
    static let failed = Problem("无法生成打印版文档，请检查文章内容。")
    static let limit = Problem("输出超过 \(Policy.maxPages) 页或 \(Policy.maxBatchBytes / Policy.mebibyte) MiB。请分成多篇导出。")
    static let replacement = "_"
    static let safeTitle = CharacterSet.alphanumerics.union(.init(charactersIn: "_- "))
    static let dot = "."
}

enum WritingOutputAction: String, CaseIterable {
    case html = "导出 HTML…"
    case pdf = "导出 PDF…"
    case print = "打印…"

    var fileType: UTType? {
        switch self {
        case .html: return .html
        case .pdf: return .pdf
        case .print: return nil
        }
    }
}

/// Capture only this tab's editable fields. Never follow a destination from Markdown.
struct WritingOutput {
    let title: String
    let blocks: [MarkdownPreviewBlock]
    let images: [String: CGImage]

    init(title: String, body: String, images: [String: CGImage]) throws {
        try MarkdownPolicy.validate(body)
        guard !body.clean.isEmpty else { throw WritingOutputPolicy.blank }
        self.title = title.clean.isEmpty ? TabPolicy.untitled : try title.checked(WritingOutputPolicy.name, limit: Policy.maxName)
        blocks = MarkdownPreviewBlock.parse(body, forOutput: true)
        guard !blocks.isEmpty else { throw WritingOutputPolicy.blank }
        for block in blocks {
            if let path = Self.picture(block), images[path] == nil { throw NoteImage.missing }
        }
        self.images = images
    }

    static func picture(_ block: MarkdownPreviewBlock) -> String? {
        guard let paragraph = block.paragraph, paragraph.role == .body else { return nil }
        return NoteImage.destination(paragraph.text)
    }

    static func render(_ action: WritingOutputAction, title: String, body: String,
                       images: [String: CGImage]) throws -> Data {
        let output = try Self(title: title, body: body, images: images)
        switch action {
        case .html: return try output.html()
        case .pdf, .print: return try WritingPDF.render(output)
        }
    }
}

struct WritingOutputMenu: View {
    private typealias UI = WritingOutputPolicy
    @EnvironmentObject private var workspace: Workspace
    @ObservedObject var session: EditorSession
    let library: Library?

    var body: some View {
        Menu {
            ForEach(WritingOutputAction.allCases, id: \.self) { action in
                Button(action.rawValue) { perform(action) }
            }
        } label: {
            Label(UI.menu, systemImage: UI.icon).labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(UI.hint).disabled(library == nil || session.pendingInput)
    }

    private func destination(_ type: UTType) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        panel.message = UI.choose
        var name = ""
        for scalar in session.tabName.unicodeScalars {
            let next = UI.safeTitle.contains(scalar) ? String(scalar) : UI.replacement
            guard name.utf8.count + next.utf8.count <= Policy.maxFileName else { break }
            name += next
        }
        if let suffix = type.preferredFilenameExtension { panel.nameFieldStringValue = name + UI.dot + suffix }
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor private func perform(_ action: WritingOutputAction) {
        guard let library, workspace.activeEditor === session, !workspace.inProgress,
              session.acceptsCommandTarget(library), !session.pendingInput, !session.closing else { return }
        let input = session.input
        guard !input.body.clean.isEmpty else { workspace.report(UI.blank); return }
        let destination = action.fileType.flatMap { self.destination($0) }
        guard action.fileType == nil || destination != nil else { return }
        guard workspace.activeEditor === session, !workspace.inProgress, !session.closing, !session.pendingInput,
              input == session.input, input.body.utf8.elementsEqual(session.input.body.utf8),
              workspace.writable.contains(where: { $0.id == library.id && $0.library.root == library.root })
        else { workspace.report(WritingPolicy.stale); return }
        var doc = session.original
        doc.body = input.body
        doc.sources.removeAll { input.removedIDs.contains($0.id) }
        let request = PictureRequest(doc, in: library, pasted: input.pasted)
        let protected = workspace.shelves.map(\.library.root) + [Desktop.home]
        workspace.inProgress = true
        Task {
            defer { workspace.inProgress = false }
            do {
                let images = await request.load(in: library, pasted: input.pasted)
                let data = try await Task.detached(priority: .userInitiated) {
                    let data = try WritingOutput.render(action, title: input.title, body: input.body, images: images)
                    if let destination, let type = action.fileType {
                        try MarkdownExport.write(data, as: type, to: destination, excluding: protected)
                    }
                    return data
                }.value
                if let destination {
                    workspace.notify(UI.done)
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                } else {
                    guard let pdf = PDFDocument(data: data),
                          let operation = pdf.printOperation(for: nil, scalingMode: .pageScaleDownToFit, autoRotate: true)
                    else { throw UI.failed }
                    operation.jobTitle = session.tabName
                    operation.run()
                }
                MarkdownLayout.log.info("Writing output prepared")
            } catch {
                MarkdownLayout.log.error("Writing output failed")
                workspace.report(error)
            }
        }
    }
}
