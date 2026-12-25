import SwiftUI
import IsleCore
import IsleStorage
import OSLog

enum FolderOpeningUI {
    static let panel = "openFolder"
    static let open = "打开知识库文件夹…"
    static let importFolder = "导入文件夹…"
    static let picker = "选择已有纸屿知识库的根文件夹（可在 iCloud 云盘中），或选择普通资料文件夹预览导入。"
    static let mountPicker = "选择要只读挂载的纸屿知识库根文件夹。"
    static let mountAction = "只读挂载"
    static let choose = "选择文件夹"
    static let review = "打开已有知识库"
    static let checking = "正在识别文件夹并核对知识库内容…"
    static let failed = "暂时无法打开文件夹"
    static let retry = "重新检查"
    static let download = "下载所需文件并检查"
    static let cancel = "取消"
    static let cloud = "iCloud 云盘"
    static let separator = " / "
    static let cloudHint = "请先等另一台 Mac 同步完成再编辑，避免两台设备同时写入同一知识库。"
    static let existing = "此知识库已连接，将保留现有访问方式。"
    static let edit = "可编辑打开"
    static let read = "只读打开"
    static let show = "前往知识库"
    static let detail = "直接使用所选文件夹，不会复制资料。可编辑打开会将后续修改写回原位置。共享资料可选择只读打开。"
    static let immutable = "直接使用所选文件夹，保留原有目录和文章，不会复制资料。"
    static let publication = "本机发布的共享库仅供查阅。请编辑原知识库后重新发布。"
    static let application = "应用内的示例资料仅供查阅。"
    static let publicationUnknown = "本机发布记录暂时不可用。为保护共享资料，只能以只读方式打开。"
    static let readOnlyMount = "原有只读订阅不会自动获得写入权限。"
    static let refresh = Problem("已连接的知识库发生了变化。请先刷新知识库，再重新打开。")
    static let stale = Problem("目录、权限或连接状态已变化，请重新检查。")
    static let duplicate = Problem("已连接同一知识库的另一个位置。请在设置中核对原连接，移除原连接后再切换到这个文件夹。")
    static let replaced = Problem("这个位置与之前连接的知识库不一致。请在设置中核对原连接。")
    static let overlapping = Problem("所选位置与已连接的知识库重叠。请选择独立的知识库根文件夹。")
    static let width: CGFloat = 464
    static let inset: CGFloat = 22
    static let spacing: CGFloat = 14
    static let gap: CGFloat = 5
    static let single = 1
    static let applicationSuffix = "app"
    static let folder = "folder"
    static let cloudIcon = "icloud"
    static let countIcon = "doc.on.doc"

    static func location(_ preview: LibraryOpening) -> String {
        let root = preview.library.root
        let parent = root.deletingLastPathComponent().lastPathComponent
        return [preview.cloud ? cloud : parent, root.lastPathComponent].joined(separator: separator)
    }

    static func count(_ library: Library) -> String {
        "\(library.folders.count) 个文件夹 · \(library.documents.count) 篇文章"
    }

    static func success(_ mode: AccessMode) -> String { "已打开知识库 · \(mode.label)" }
}

/// Access belongs to this Mac. A path match alone cannot rebind another
/// identity, nor can a matching library ID replace a connected copy elsewhere.
enum FolderOpeningChoice: Equatable, Sendable {
    case existing(AccessMode)
    case readOnly(String)
    case personal

    private typealias UI = FolderOpeningUI

    enum Action: Sendable { case show, read, edit }

    func access(for action: Action) throws -> AccessMode {
        switch (self, action) {
        case let (.existing(mode), .show): return mode
        case (.readOnly, .read), (.personal, .read): return .readOnly
        case (.personal, .edit): return .editor
        default: throw UI.stale
        }
    }

    static func resolve(_ preview: LibraryOpening, shelves: [Shelf], mounts: [Mount],
                        publications: [PublicationRecord]?) throws -> Self {
        let library = preview.library
        let root = library.root
        let matching = shelves.filter { $0.id == library.id || $0.library.root.path == root.path }
        if let live = matching.first {
            guard matching.count == UI.single, live.id == library.id else { throw UI.replaced }
            guard live.library.root.path == root.path else { throw UI.duplicate }
            guard live.library.revision == library.revision else { throw UI.refresh }
            return .existing(live.mode)
        }
        let dormant = mounts.filter { $0.id == library.id || $0.path == root.path }
        if let mount = dormant.first {
            guard dormant.count == UI.single, mount.id == library.id else { throw UI.replaced }
            guard mount.path == root.path else { throw UI.duplicate }
            if mount.mode == .readOnly { return .readOnly(UI.readOnlyMount) }
            guard mount.mode == .editor else { throw UI.stale }
        }
        guard !shelves.contains(where: { PublicationPolicy.intersects($0.library.root, root) }) else {
            throw UI.overlapping
        }
        if let reason = preview.readOnlyReason { return .readOnly(reason) }
        if root.pathComponents.contains(where: { ($0 as NSString).pathExtension.lowercased() == UI.applicationSuffix }) {
            return .readOnly(UI.application)
        }
        guard let publications else { return .readOnly(UI.publicationUnknown) }
        if publications.contains(where: { $0.id == library.id || PublicationPolicy.intersects($0.destination, root) }) {
            return .readOnly(UI.publication)
        }
        return .personal
    }
}

extension Workspace {
    func folderOpeningChoice(_ preview: LibraryOpening) throws -> FolderOpeningChoice {
        try FolderOpeningChoice.resolve(preview, shelves: shelves, mounts: local.mounts, publications: publications?.items)
    }
}

struct FolderOpeningSheet: View {
    private typealias UI = FolderOpeningUI
    let root: URL
    @EnvironmentObject private var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var phase: Phase = .checking
    @UIState private var request = UUID()
    @UIState private var download = false
    @UIState private var running = false

    private enum Phase {
        case checking, ordinary
        case library(LibraryOpening, FolderOpeningChoice)
        case failure(String)
    }

    var body: some View {
        Group {
            if case .ordinary = phase {
                ImportPreview(urls: [root])
            } else {
                VStack(alignment: .leading, spacing: UI.spacing) {
                    switch phase {
                    case .checking, .ordinary:
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(UI.checking)
                        }
                    case let .failure(message):
                        Text(UI.failed).font(.headline)
                        Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                    case let .library(preview, choice):
                        details(preview, choice: choice)
                    }
                    HStack {
                        if running { ProgressView().controlSize(.small) }
                        Spacer()
                        Button(UI.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                        if case .failure = phase {
                            Button(UI.download) { restart(download: true) }
                            Button(UI.retry) { restart(download: false) }.keyboardShortcut(.defaultAction)
                        } else if case let .library(preview, choice) = phase {
                            if case .existing = choice {
                                Button(UI.show) { submit(preview, action: .show) }.keyboardShortcut(.defaultAction)
                            } else {
                                Button(UI.read) { submit(preview, action: .read) }.keyboardShortcut(.defaultAction)
                                if choice == .personal {
                                    Button(UI.edit) { submit(preview, action: .edit) }
                                }
                            }
                        }
                    }
                }
                .padding(UI.inset).frame(width: UI.width)
                .disabled(running).interactiveDismissDisabled(running)
                .task(id: request) { await inspect() }
            }
        }
    }

    private func details(_ preview: LibraryOpening, choice: FolderOpeningChoice) -> some View {
        let library = preview.library
        return VStack(alignment: .leading, spacing: UI.spacing) {
            Text(UI.review).font(.headline).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: UI.gap) {
                Text(verbatim: library.name).font(.title2.weight(.semibold))
                    .lineLimit(UI.single).truncationMode(.middle).help(library.name)
                Label(UI.count(library), systemImage: UI.countIcon)
                Label(UI.location(preview), systemImage: preview.cloud ? UI.cloudIcon : UI.folder)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(UI.single).truncationMode(.middle)
                    .help(library.root.path)
            }
            Divider()
            switch choice {
            case .personal: Text(UI.detail)
            case .existing: Text(UI.existing)
            case let .readOnly(reason):
                Text(UI.immutable)
                Text(reason).foregroundStyle(.secondary)
            }
            if preview.cloud {
                Text(UI.cloudHint).font(.callout).foregroundStyle(Ink.accent)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func restart(download: Bool) {
        self.download = download
        phase = .checking
        request = UUID()
    }

    private func inspect() async {
        guard case .checking = phase else { return }
        let url = root, allowDownload = download
        let job = Task.detached(priority: .userInitiated) {
            try LibraryOpening.inspect(url, download: allowDownload)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            try Task.checkCancellation()
            if let result {
                phase = .library(result, try workspace.folderOpeningChoice(result))
            } else {
                phase = .ordinary
            }
        } catch {
            if !Task.isCancelled {
                Desktop.log.error("Folder inspection failed")
                phase = .failure(error.localizedDescription)
            }
        }
    }

    private func submit(_ preview: LibraryOpening, action: FolderOpeningChoice.Action) {
        guard !running, !workspace.inProgress else { return }
        running = true
        Task {
            defer { running = false }
            do { try await workspace.openLibraryFolder(preview, action: action) }
            catch {
                Desktop.log.error("Folder connection rejected")
                phase = .failure(error.localizedDescription)
            }
        }
    }
}
