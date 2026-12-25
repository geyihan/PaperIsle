import SwiftUI
import IsleCore
import IsleStorage
import QuickLookUI
import OSLog
import Darwin

extension AttachmentFormat.Kind {
    var symbol: String {
        switch self {
        case .word: return "doc.richtext"
        case .workbook: return "tablecells"
        case .slides: return "rectangle.on.rectangle"
        case .image: return "photo"
        case .pdf: return "doc.viewfinder"
        case .text: return "doc.text"
        }
    }
}

extension Source {
    var attachmentKind: AttachmentFormat.Kind {
        AttachmentFormat.kind(ext: (name as NSString).pathExtension)
    }
}

/// Quick Look receives an independent read-only file. Its asynchronous read can
/// outlive the library lock and must not open a replacement from a shared disk.
final class AttachmentPreviewFile: @unchecked Sendable {
    private enum Settings {
        static let directory = "PaperIsle-Preview-"
        static let stem = "原件"
        static let folderPermissions = mode_t(S_IRWXU)
        static let filePermissions = mode_t(S_IRUSR)
    }
    private let directory: URL
    let url: URL

    init(_ source: Source, in library: Library) throws {
        let origin = try LibraryStore.sourceURL(source, in: library)
        try Task.checkCancellation()
        // Recheck the exact bytes copied after the path verification. A mounted
        // folder can be replaced between the two calls.
        let bytes = try LibraryStore.attachmentPreviewBytes(at: origin, for: source)
        try Task.checkCancellation()
        let base = FileManager.default.temporaryDirectory
        let home = base.appending(path: Settings.directory + UUID().uuidString, directoryHint: .isDirectory)
        guard mkdir(home.path, Settings.folderPermissions) == 0 else { throw Problem("无法建立临时预览目录。") }
        let file = home.appending(path: Settings.stem).appendingPathExtension(origin.pathExtension)
        do {
            try bytes.write(to: file, options: .withoutOverwriting)
            guard chmod(file.path, Settings.filePermissions) == 0 else { throw Problem("无法设置临时预览文件权限。") }
        } catch {
            try? FileManager.default.removeItem(at: home)
            throw error
        }
        directory = home
        url = file
    }

    deinit {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Desktop.log.warning("Temporary attachment preview cleanup failed") }
    }
}

private struct SystemPreview: NSViewRepresentable {
    let file: AttachmentPreviewFile

    func makeNSView(context: Context) -> QLPreviewView {
        let view: QLPreviewView = QLPreviewView(frame: .zero, style: .normal)
        view.shouldCloseWithWindow = false
        view.autostarts = false
        view.previewItem = file.url as NSURL
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        if nsView.previewItem?.previewItemURL != file.url { nsView.previewItem = file.url as NSURL }
    }

    static func dismantleNSView(_ nsView: QLPreviewView, coordinator: ()) {
        nsView.close()
    }
}

struct AttachmentPreview: View {
    let library: Library
    let source: Source
    @UIState private var file: AttachmentPreviewFile?
    @UIState private var problem = ""

    var body: some View {
        Group {
            if let file { SystemPreview(file: file) }
            else if !problem.isEmpty {
                BlankState(symbol: "exclamationmark.triangle", title: "无法预览原件", detail: problem)
            } else { ProgressView("正在核对原件…").controlSize(.small) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: source.id) {
            file = nil
            problem = ""
            let work = Task.detached(priority: .userInitiated) { try AttachmentPreviewFile(source, in: library) }
            do {
                let value = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                if !Task.isCancelled { file = value }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }
}

struct AttachmentSheet: View {
    let library: Library
    let source: Source
    @Environment(\.dismiss) private var dismiss
    @UIState private var error = ""
    private enum Layout {
        static let width: CGFloat = 740, height: CGFloat = 520
        static let inset: CGFloat = 16
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(source.name, systemImage: source.attachmentKind.symbol)
                    .lineLimit(1).truncationMode(.middle).font(.headline)
                Spacer()
                Text("快速查看").foregroundStyle(.secondary)
            }.padding(Layout.inset)
            Divider()
            AttachmentPreview(library: library, source: source)
            Divider()
            HStack {
                Button("在访达中显示库内副本") {
                    Task {
                        do {
                            let url = try await Task.detached { try LibraryStore.sourceURL(source, in: library) }.value
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } catch { self.error = error.localizedDescription }
                    }
                }
                if !error.isEmpty { Text(error).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(Layout.inset)
        }.frame(width: Layout.width, height: Layout.height)
        .paperPanelBackground()
    }
}
