import SwiftUI
import OSLog
import IsleCore

struct FolderSyncSheet: View {
    private enum Layout {
        static let width: CGFloat = 672
        static let height: CGFloat = 474
        static let padding: CGFloat = 20
        static let gap: CGFloat = 12
        static let smallGap: CGFloat = 6
        static let radius: CGFloat = 6
        static let rowHeight: CGFloat = 32
        static let hintLines = 2
        static func size(_ bytes: Int) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
        }
    }

    let library: Library
    let folderID: UUID?
    @EnvironmentObject private var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var request = UUID()
    @UIState private var chosen: URL?
    @UIState private var record: FolderSync.Record?
    @UIState private var preview: FolderSync.Preview?
    @UIState private var selection = Set<String>()
    @UIState private var issue = ""
    @UIState private var scanning = true
    @UIState private var running = false
    @UIState private var confirmingRemoval = false

    private var target: FolderSync.Target { .init(libraryID: library.id, folderID: folderID) }
    private var protected: [URL] { model.shelves.map(\.library.root) + [Desktop.home] }
    private var selected: [FolderSync.Change] { preview?.changes.filter { selection.contains($0.id) } ?? [] }
    private var fileCount: Int { selected.filter { $0.file != nil }.count }
    private var amount: Int { selected.reduce(0) { $0 + $1.bytes } }
    private var action: String {
        if record == nil { return fileCount == 0 ? "保存关联" : "关联并导入" }
        return fileCount == 0 ? "确认移除记录" : "应用所选"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text("同步访达文件夹").font(.title2.weight(.semibold))
                Spacer()
                if record != nil {
                    Button("解除关联…") { confirmingRemoval = true }.disabled(scanning)
                }
            }
            VStack(alignment: .leading, spacing: Layout.smallGap) {
                HStack {
                    Text("来源").foregroundStyle(Ink.secondary)
                    let path = record?.source.path ?? chosen?.path ?? "尚未关联访达文件夹"
                    Text(path).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                    Spacer()
                    if record == nil {
                        Button("选择来源…") {
                            if let folder = FilePanels.directory("选择要从中读取资料的访达文件夹。", action: "检查变动") {
                                chosen = folder
                                request = UUID()
                            }
                        }.disabled(scanning)
                    }
                    if record != nil || chosen != nil {
                        Button("重新检查") { request = UUID() }.disabled(scanning)
                    }
                }
                HStack {
                    Text("导入").foregroundStyle(Ink.secondary)
                    let path = library.name + " / " + library.folderPath(folderID)
                    Text(path).lineLimit(1).truncationMode(.middle).help(path)
                    if fileCount > 0 {
                        Spacer()
                        MCPDestinationNotice(library: library, folderID: folderID,
                                             placement: .imports(selected.compactMap { $0.file?.folders }))
                    }
                }
            }
            review
            Text("按来源内的相对路径导入。新增和修改另存为新文档，同目录相同内容跳过。确认移除只更新本机记录，已导入文档和访达原件保持原样。")
                .font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            if !issue.isEmpty {
                Text(issue).foregroundStyle(.red).lineLimit(Layout.hintLines).help(issue).textSelection(.enabled)
            } else if amount > Policy.maxBatchBytes {
                Text("单批最多 \(Layout.size(Policy.maxBatchBytes))，请减少勾选。").foregroundStyle(.red)
            }
            Divider()
            HStack {
                if preview != nil {
                    Text("导入 \(fileCount) 份 · \(Layout.size(amount))　确认移除 \(selection.count - fileCount) 条")
                        .foregroundStyle(Ink.secondary).monospacedDigit()
                }
                Spacer()
                if running { ProgressView().controlSize(.small) }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if preview != nil && (record == nil || !selection.isEmpty) {
                    Button(action) { apply() }.keyboardShortcut(.defaultAction)
                        .disabled(scanning || model.inProgress || amount > Policy.maxBatchBytes)
                }
            }
        }
        .padding(Layout.padding).frame(width: Layout.width, height: Layout.height)
        .disabled(running).interactiveDismissDisabled(running)
        .task(id: request) { await inspect() }
        .confirmationDialog("解除访达文件夹关联？", isPresented: $confirmingRemoval) {
            Button("解除关联", role: .destructive) { unlink() }
            Button("取消", role: .cancel) {}
        } message: { Text("仅清除当前目录的本机关联记录。访达原件和库内文档均保留。") }
    }

    @ViewBuilder private var review: some View {
        if scanning {
            HStack(spacing: Layout.gap) {
                ProgressView().controlSize(.small)
                Text("正在检查来源和文件内容…").foregroundStyle(Ink.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let preview {
            VStack(spacing: 0) {
                HStack(spacing: Layout.gap) {
                    let changes = preview.changes
                    let all = selection.count == changes.count
                    Button(all ? "取消全选" : "全选") { selection = all ? [] : Set(changes.map(\.id)) }
                        .buttonStyle(.link).disabled(changes.isEmpty)
                    Text("变动 \(changes.count) 项")
                    Spacer()
                    if preview.summary.skipped > 0 {
                        Text("跳过 \(preview.summary.skipped) 项")
                            .help(preview.summary.examples.joined(separator: "\n"))
                    }
                }.font(.callout).foregroundStyle(Ink.secondary)
                    .padding(.horizontal, Layout.gap).frame(height: Layout.rowHeight).background(Ink.chrome)
                Divider()
                if preview.changes.isEmpty {
                    BlankState(symbol: "checkmark.circle", title: "没有待处理变动",
                               detail: record == nil ? "保存关联后，可再次打开此窗口检查新资料。" : "以后打开此窗口时会重新检查。")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(preview.changes) { item in
                                Toggle(isOn: Binding(get: { selection.contains(item.id) }, set: { on in
                                    if on { selection.insert(item.id) } else { selection.remove(item.id) }
                                })) {
                                    HStack(spacing: Layout.gap) {
                                        Text(item.kind.rawValue).foregroundStyle(item.kind == .modified ? Ink.accent : Ink.secondary)
                                        Text(item.id).lineLimit(1).truncationMode(.middle).help(item.id)
                                        Spacer()
                                        Text(item.file == nil ? "保留库内文档" : Layout.size(item.bytes))
                                            .font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                                    }
                                }.toggleStyle(.checkbox).frame(height: Layout.rowHeight)
                            }
                        }.padding(.horizontal, Layout.gap)
                    }.frame(maxHeight: .infinity)
                }
            }.background(Ink.sheet).clipShape(RoundedRectangle(cornerRadius: Layout.radius))
                .overlay { RoundedRectangle(cornerRadius: Layout.radius).strokeBorder(Ink.edge) }
        } else {
            BlankState(symbol: "folder", title: issue.isEmpty ? "选择一个来源文件夹" : "暂时无法检查",
                       detail: "仅在打开此窗口或点“重新检查”时扫描，勾选并确认后才会导入。")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func inspect() async {
        scanning = true
        preview = nil
        selection = []
        issue = ""
        defer { if !Task.isCancelled { scanning = false } }
        let store = FolderSyncStore(target: target)
        let chosen = self.chosen, protected = self.protected, library = self.library
        do {
            let existing = try await Task.detached { try store.load() }.value
            try Task.checkCancellation()
            record = existing
            guard existing != nil || chosen != nil else { return }
            let job = Task.detached(priority: .userInitiated) {
                try FolderSync.scan(store.target, library: library, prior: existing, chosen: existing == nil ? chosen : nil,
                                    excluding: protected)
            }
            let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            try Task.checkCancellation()
            preview = result
            selection = Set(result.changes.map(\.id))
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    private func apply() {
        guard !running, !scanning, !model.inProgress, let preview else { return }
        let store = FolderSyncStore(target: target)
        let protected = self.protected, selection = self.selection, record = self.record
        running = true
        issue = ""
        Task {
            defer { running = false }
            var imported = false
            do {
                let pending = try await Task.detached(priority: .userInitiated) {
                    guard try store.load() == record else { throw FolderSync.Settings.changed }
                    return try preview.prepare(selection, excluding: protected)
                }.value
                guard !model.inProgress, model.writable.contains(where: {
                    $0.id == library.id && $0.library.revision == library.revision
                }) else { throw Problem("目标知识库已更新或只读，请重新打开此窗口。") }
                if !pending.files.isEmpty {
                    try await model.importBatch(pending.files, libraryID: library.id, folderID: folderID, tags: [])
                    imported = true
                    let destination = Scope.place(library.id, folderID)
                    if model.scope != destination { model.setScope(destination) }
                }
                try await Task.detached { try store.replace(record, with: pending.record) }.value
                if !imported {
                    dismiss()
                    model.notify(record == nil ? "已保存访达关联" : "已更新来源记录，库内文档保持不变")
                }
            } catch {
                FolderSync.Settings.log.error("Finder apply failed, import completed \(imported)")
                if imported { model.report(Problem("所选资料已处理，本机同步记录未能保存。重新检查时会按内容去重。")) }
                else { issue = error.localizedDescription }
            }
        }
    }

    private func unlink() {
        guard let record, !running, !scanning else { return }
        running = true
        let store = FolderSyncStore(target: target)
        Task {
            defer { running = false }
            do {
                try await Task.detached { try store.replace(record, with: nil) }.value
                dismiss()
                model.notify("已解除本机关联，文档和原件均已保留")
            } catch { issue = error.localizedDescription }
        }
    }
}
