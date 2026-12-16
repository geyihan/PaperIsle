import SwiftUI
import IsleCore
import OSLog

enum BackupLayout {
    static let menu = "备份与恢复…"
    static let title = "备份与恢复"
    static let icon = "externaldrive.badge.timemachine"
    static let help = "备份整个知识库，或校验并恢复备份  ⌥⌘B"
    static let key: KeyEquivalent = "b"
    static let width: CGFloat = 762
    static let height: CGFloat = 526
    static let inset: CGFloat = 20
    static let gap: CGFloat = 10
    static let compact: CGFloat = 4
    static let identifierLength = 8
    static let lines = 2
    static let comparisonHeight: CGFloat = 225
    static let date = Date.FormatStyle.dateTime.year().month().day().hour().minute().second()
        .locale(Locale(identifier: "zh_CN"))

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

@MainActor
struct BackupSheet: View {
    private typealias Layout = BackupLayout
    private struct OutputKey: Equatable {
        var id: UUID?
        var parent: URL?
    }

    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var action: BackupAction
    @UIState private var selected: UUID?
    @UIState private var archive: URL?
    @UIState private var token = UUID()
    @UIState private var parent: URL?
    @UIState private var recent: [URL] = []
    @UIState private var preview: BackupPreview?
    @UIState private var plan: BackupPlan?
    @UIState private var result: BackupResult?
    @UIState private var inspectionError: String?
    @UIState private var catalogError: String?
    @UIState private var outputError: String?
    @UIState private var writeError: String?
    @UIState private var writer: Task<Void, Never>?
    @UIState private var cancelling = false

    init(model: Workspace, shelf: Shelf?) {
        self.model = model
        _action = UIState(initialValue: shelf == nil ? .restore : .create)
        _selected = UIState(initialValue: shelf?.id ?? model.writable.first?.id ?? model.shelves.first?.id)
    }

    private var input: BackupSource {
        BackupSource(action, selected: selected, archive: archive, shelves: model.shelves, token: token)
    }
    private var current: BackupPreview? { preview?.source == input ? preview : nil }
    private var output: OutputKey { OutputKey(id: current?.id, parent: parent) }
    private var ready: BackupPlan? {
        guard let plan, output == OutputKey(id: plan.preview.id, parent: plan.parent) else { return nil }
        return plan
    }
    private var busy: Bool { writer != nil || model.inProgress }
    private var creating: Bool { action == .create }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(Layout.title).font(.title3.weight(.semibold))
                Spacer()
                if result == nil {
                    Picker(Layout.title, selection: $action) {
                        ForEach(BackupAction.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                    }.labelsHidden().pickerStyle(.segmented).fixedSize().disabled(busy)
                        .onChange(of: action) { _, _ in parent = nil; token = UUID() }
                }
            }
            Divider()
            if let result {
                receipt(result)
            } else {
                selection.disabled(busy)
                details.frame(maxWidth: .infinity, maxHeight: .infinity)
                if current != nil {
                    Divider()
                    location.disabled(busy)
                }
            }
            if let writeError { warning(writeError) }
            actions
        }
        .padding(Layout.inset)
        .frame(width: Layout.width, height: Layout.height)
        .interactiveDismissDisabled(busy)
        .task(id: input) { [input] in await inspect(input) }
        .task(id: output) { [output] in await preflight(output) }
        .task(id: token) { await listLocal() }
    }

    private var selection: some View {
        HStack {
            if creating {
                Picker("知识库", selection: $selected) {
                    if selected == nil { Text("选择知识库").tag(UUID?.none) }
                    ForEach(model.shelves) { shelf in
                        Text("\(shelf.library.name) · \(shelf.mode.label) · \(shelf.id.uuidString.prefix(Layout.identifierLength))")
                            .tag(Optional(shelf.id))
                    }
                }.lineLimit(1)
            } else {
                Menu("本机备份") {
                    if recent.isEmpty {
                        Text(catalogError ?? "本机目录中暂无备份")
                    }
                    ForEach(recent, id: \.self) { item in
                        Button(item.lastPathComponent) { choose(item) }
                    }
                }.fixedSize()
                Button("选择备份…") {
                    if let directory = FilePanels.directory("选择纸屿创建的外层备份文件夹，保留其中的备份记录和知识库目录。", action: "校验备份") {
                        choose(directory)
                    }
                }
                if let archive { path(archive) }
            }
            Spacer(minLength: .zero)
            IconButton("arrow.clockwise", "刷新并重新校验") { token = UUID() }
        }
    }

    @ViewBuilder private var details: some View {
        if let current {
            ScrollView {
                VStack(alignment: .leading, spacing: Layout.gap) {
                    summary(current)
                    if let comparison = current.comparison {
                        BackupComparisonView(comparison: comparison)
                            .frame(height: Layout.comparisonHeight)
                    } else if creating {
                        Divider()
                        explanation("备份范围", "已保存的文档、所有层级的文件夹、标签、属性、双链绑定和被引用的原件。")
                        explanation("留在本机", "草稿、历史版本、回收站、摘录、收藏、阅读记录、模板和搜索索引。")
                        explanation("存放位置", "备份文件未加密。与原库放在同一块磁盘上时，磁盘损坏可能同时丢失原库和备份。")
                    } else {
                        Divider()
                        explanation("本机未加载原库", "已独立校验备份，无法显示与当前库的差异。仍可恢复为新库。")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let inspectionError {
            BlankState(symbol: "exclamationmark.triangle", title: "校验未通过", detail: inspectionError)
        } else if !creating && archive == nil {
            BlankState(symbol: Layout.icon, title: "选择一份备份进行校验",
                       detail: catalogError ?? "从「本机备份」选择，或打开其他位置的外层备份文件夹。\n校验会检查清单、正文和原件，可先查看差异再恢复。")
        } else if creating && selected == nil {
            BlankState(symbol: "books.vertical", title: "没有已加载的知识库", detail: "仍可从「校验与恢复」找回备份。")
        } else {
            ProgressView("正在校验清单、正文和原件…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func summary(_ value: BackupPreview) -> some View {
        VStack(alignment: .leading, spacing: Layout.compact) {
            HStack {
                Label("校验通过", systemImage: "checkmark.circle").foregroundStyle(Ink.accent)
                Text(value.library.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let archive = value.archive {
                    Text(archive.created.formatted(Layout.date)).fixedSize()
                }
                Text("格式 \(value.usage.schema)").foregroundStyle(Ink.secondary).fixedSize()
            }
            let usage = value.usage
            Text("\(value.library.documents.count) 篇文档  ·  \(value.library.folders.count) 个文件夹  ·  \(usage.originals.count) 份原件  ·  正文和原件 \(Layout.bytes(Int64(usage.contentBytes)))")
                .font(.callout).foregroundStyle(Ink.secondary)
            if value.library.hierarchical {
                Text("分层 Markdown 与配图另占 " + Layout.bytes(Int64(usage.wikiBytes)))
                    .font(.callout).foregroundStyle(Ink.secondary)
            }
            if creating { path(value.library.root) }
        }
    }

    private func explanation(_ name: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Layout.inset) {
            Text(name).fontWeight(.medium).fixedSize()
            Text(detail).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, Layout.compact)
    }

    private var location: some View {
        VStack(alignment: .leading, spacing: Layout.compact) {
            HStack {
                Text(creating ? "备份位置" : "新库位置")
                if let target = ready?.destination.url {
                    path(target)
                } else if let parent {
                    path(parent)
                } else { Text("本机默认目录").foregroundStyle(Ink.secondary) }
                Spacer(minLength: .zero)
                if parent != nil { Button("使用默认目录") { parent = nil } }
                Button("更改位置…") {
                    if let url = FilePanels.directory("选择存放新文件夹的位置，不会覆盖已有文件。", action: "选择位置") {
                        parent = url
                    }
                }
            }
            if let outputError {
                warning(outputError)
            } else if let target = ready?.destination {
                Text("含清单与安全余量需 \(Layout.bytes(target.requiredBytes))，磁盘可用 \(Layout.bytes(target.availableBytes))")
                    .foregroundStyle(Ink.secondary).font(.callout)
            } else { Text("正在检查位置和可用空间…").foregroundStyle(Ink.secondary) }
        }
    }

    private func path(_ url: URL) -> some View {
        Text(verbatim: url.path).lineLimit(1).truncationMode(.middle).help(url.path)
            .textSelection(.enabled).font(.callout).foregroundStyle(Ink.secondary)
    }

    private func warning(_ text: String) -> some View {
        Text(verbatim: text).font(.callout).foregroundStyle(Ink.accent).lineLimit(Layout.lines).help(text)
    }

    private func receipt(_ value: BackupResult) -> some View {
        VStack(spacing: Layout.gap) {
            Spacer()
            Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(Ink.accent)
            switch value {
            case .created(let backup):
                Text("已备份并校验「\(backup.library.name)」").font(.headline).lineLimit(Layout.lines)
                Text("若要移动备份，请保留整个外层文件夹。").foregroundStyle(Ink.secondary)
            case .restored(let library):
                Text("已恢复「\(library.name)」为独立新库").font(.headline).lineLimit(Layout.lines)
                Text("原库和备份均未改动。新库尚未挂载，可单独只读打开。").foregroundStyle(Ink.secondary)
            }
            path(value.url)
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([value.url]) }
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    @ViewBuilder private var actions: some View {
        HStack {
            if let writer {
                ProgressView().controlSize(.small)
                Text(cancelling ? "正在取消…" : (creating ? "正在创建并校验备份…" : "正在恢复并校验新库…"))
                Spacer()
                Button("取消操作") { cancelling = true; writer.cancel() }.disabled(cancelling)
            } else if let result {
                switch result {
                case .created(let backup):
                    Button("校验与恢复此备份") {
                        self.result = nil
                        action = .restore
                        choose(backup.root)
                    }
                case .restored(let library):
                    Button("只读打开新库") {
                        Task {
                            do { try await model.openRestored(library) }
                            catch { writeError = error.localizedDescription }
                        }
                    }
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                if !creating && current != nil {
                    Text(current?.comparison == nil ? "恢复使用新库标识，不覆盖原库。" : "对比的是已加载版本。恢复使用新库标识，不覆盖原库。").font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(creating ? "创建备份" : "恢复为新库") { commit() }
                    .keyboardShortcut(.defaultAction).disabled(ready == nil)
            }
        }.disabled(model.inProgress && writer == nil)
    }

    private func choose(_ directory: URL) {
        archive = directory
        token = UUID()
    }

    private func commit() {
        guard !busy, let ready else { return }
        writeError = nil
        writer = Task {
            defer { writer = nil; cancelling = false }
            do {
                result = try await model.performBackup(ready)
            } catch {
                writeError = error is CancellationError ? "已取消，未写入新目录。" : error.localizedDescription
            }
        }
    }

    private func listLocal() async {
        guard !creating else { return }
        do {
            let entries = try await background { try BackupLocal.recent() }
            guard !Task.isCancelled else { return }
            catalogError = nil
            recent = entries
        } catch {
            guard !Task.isCancelled else { return }
            recent = []
            catalogError = error.localizedDescription
        }
    }

    private func inspect(_ request: BackupSource) async {
        guard input == request, !Task.isCancelled else { return }
        preview = nil
        inspectionError = nil
        writeError = nil
        guard request.selected != nil || request.archive != nil else { return }
        let shelves = model.shelves
        do {
            let next = try await background { try BackupPreview(request, shelves: shelves) }
            guard input == request, !Task.isCancelled else { return }
            preview = next
        } catch {
            guard input == request, !Task.isCancelled else { return }
            Desktop.log.error("Backup preview rejected")
            inspectionError = error.localizedDescription
        }
    }

    private func preflight(_ request: OutputKey) async {
        guard output == request, !Task.isCancelled else { return }
        plan = nil
        outputError = nil
        writeError = nil
        guard let current else { return }
        do {
            let next = try await background { try BackupPlan(current, parent: request.parent) }
            guard output == request, !Task.isCancelled else { return }
            plan = next
        } catch {
            guard output == request, !Task.isCancelled else { return }
            Desktop.log.error("Backup destination unavailable")
            outputError = error.localizedDescription
        }
    }

    private func background<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let job = Task.detached(priority: .userInitiated, operation: operation)
        return try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }
}
