import SwiftUI
import IsleCore
import IsleStorage

enum MigrationUI {
    static let panel = "migration-"
    static let migrateMenu = "迁移到 Markdown 库…", rollbackMenu = "检查迁移备份与回退…"
    static let migrate = "迁移到 Markdown 库", rollback = "回退到迁移前的版本"
    static let backup = "创建并验证独立备份", convert = "转换正文和配图"
    static let verify = "核对两份知识库", exchange = "检查草稿、撤销授权并切换目录"
    static let checking = "只读检查文件、关联和磁盘空间…", retry = "重新预检"
    static let stop = "停止", stopping = "正在停止…", done = "完成", close = "关闭"
    static let start = "备份并迁移", resume = "继续迁移", revert = "回退并保留新版"
    static let location = "备份和副本", reveal = "在访达中显示"
    static let notice = "切换会撤销本机所有客户端对此库的 MCP 授权。重新授权前，客户端无法读取此库。"
    static let confirm = "已停止其他设备和编辑器对这个库的写入"
    static let interrupted = "操作已停止。完整的备份和副本会保留，重新预检后可以继续。"
    static let accessHint = "已进入切换阶段，原授权可能已撤销。请在 MCP 设置中核对。"
    static let paused = "操作未完成"
    static let created = "已切换到 Markdown 库"
    static let restored = "已恢复迁移前的知识库"
    static let migrated = "原路径已启用自动刷新。Alternate 保留完整旧库，Backup 可用于独立恢复。其他设备需使用支持新格式的纸屿。"
    static let reverted = "原路径已切回旧格式。迁移后新增和修改的内容仍在 Alternate 中，未合并到旧库。"
    static let overview = "保留原路径、文档标识和本机历史。受管正文和原件会复制到新库，其他文件保留在原库。旧版纸屿无法打开新格式。"
    static let reuse = "已找到可继续的迁移。切换前将重新核验已有备份和副本。"
    static let fallback = "原路径将恢复为迁移前的完整旧库。之后的修改会随当前库移到 Alternate，需在该副本中查阅。"
    static let cloud = "云盘会同步备份和副本。等同步完成后再用另一台 Mac 打开，请勿在两台设备上同时操作。"
    static let originals = "仅包含原件的文档继续保留原件，新 Markdown 文件的正文可能为空。"
    static let width: CGFloat = 504
    static let inset: CGFloat = 22
    static let spacing: CGFloat = 14
    static let gap: CGFloat = 6

    static func label(_ step: LibraryMigration.Step) -> String {
        switch step {
        case .backup: backup
        case .convert: convert
        case .verify: verify
        case .exchange: exchange
        }
    }
}

@MainActor @Observable
private final class MigrationProgress {
    var step: LibraryMigration.Step?
    var cancelling = false
}

struct MigrationSheet: View {
    private typealias UI = MigrationUI
    @ObservedObject var model: Workspace
    let library: Library
    @Environment(\.dismiss) private var dismiss
    @UIState private var plan: LibraryMigration?
    @UIState private var failure: String?
    @UIState private var accepted = false
    @UIState private var finished = false
    @UIState private var request = UUID()
    @UIState private var progress = MigrationProgress()
    @UIState private var worker: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: UI.spacing) {
            Label(library.markdownNative ? UI.rollback : UI.migrate,
                  systemImage: library.markdownNative ? "arrow.uturn.backward" : "doc.on.doc")
                .font(.headline)
            VStack(alignment: .leading, spacing: UI.gap) {
                Text(verbatim: library.name).font(.title2.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle).help(library.root.path)
                Text(FolderOpeningUI.count(library)).foregroundStyle(.secondary)
            }
            Divider()
            if let failure {
                Label(UI.paused, systemImage: "exclamationmark.triangle")
                Text(verbatim: failure).textSelection(.enabled)
            } else if let plan {
                if finished {
                    Label(plan.rollback ? UI.restored : UI.created, systemImage: "checkmark.circle")
                        .font(.headline).foregroundStyle(.green)
                    Text(plan.rollback ? UI.reverted : UI.migrated)
                } else if let step = progress.step {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(progress.cancelling ? UI.stopping : UI.label(step))
                    }
                } else {
                    review(plan)
                }
                LabeledContent(UI.location) {
                    Text(verbatim: plan.directory.lastPathComponent).lineLimit(1)
                        .truncationMode(.middle).help(plan.directory.path).textSelection(.enabled)
                }.font(.callout).foregroundStyle(.secondary)
            } else {
                HStack { ProgressView().controlSize(.small); Text(UI.checking) }
            }
            Divider()
            actions
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(UI.inset).frame(width: UI.width)
        .interactiveDismissDisabled(worker != nil)
        .task(id: request) { await inspect() }
        .onDisappear { worker?.cancel() }
    }

    @ViewBuilder private func review(_ plan: LibraryMigration) -> some View {
        if plan.rollback {
            Text(UI.fallback)
        } else {
            Text(UI.overview)
            if plan.nextStep != .backup { Text(UI.reuse).foregroundStyle(.secondary) }
            if plan.library.documents.contains(where: { $0.body.isEmpty && !$0.sources.isEmpty }) {
                Text(UI.originals).font(.callout)
            }
            let size = ByteCountFormatter.string(fromByteCount: plan.requiredBytes, countStyle: .file)
            Text("\(plan.originalCount) 份独立原件 · 预计另需 \(size)").font(.callout).foregroundStyle(.secondary)
        }
        Text(UI.notice)
        if plan.cloud { Text(UI.cloud).foregroundStyle(Ink.accent) }
        Toggle(UI.confirm, isOn: $accepted).toggleStyle(.checkbox)
    }

    private var actions: some View {
        HStack {
            Spacer()
            if let worker {
                Button(UI.stop) { progress.cancelling = true; worker.cancel() }
                    .disabled(progress.cancelling || progress.step == .exchange)
            } else if finished, let plan {
                Button(UI.reveal) { NSWorkspace.shared.activateFileViewerSelecting([plan.directory]) }
                Button(UI.done) { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Button(UI.close) { dismiss() }.keyboardShortcut(.cancelAction)
                if failure != nil {
                    let directory = LibraryMigration.location(for: library)
                    if FileManager.default.fileExists(atPath: directory.path) {
                        Button(UI.reveal) { NSWorkspace.shared.activateFileViewerSelecting([directory]) }
                    }
                    Button(UI.retry) {
                        failure = nil
                        plan = nil
                        accepted = false
                        request = UUID()
                    }
                } else if let plan {
                    Button(plan.rollback ? UI.revert : (plan.nextStep == .backup ? UI.start : UI.resume)) {
                        commit(plan)
                    }.buttonStyle(.borderedProminent).disabled(!accepted || model.inProgress)
                }
            }
        }
    }

    private func inspect() async {
        do {
            try model.requireMigrationReady(library)
            let job = Task.detached(priority: .userInitiated) { [library] in try LibraryMigration.inspect(library) }
            let value = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            try Task.checkCancellation()
            plan = value
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    private func commit(_ plan: LibraryMigration) {
        guard worker == nil, accepted else { return }
        let status = MigrationProgress()
        status.step = plan.nextStep
        progress = status
        worker = Task {
            defer { worker = nil }
            do {
                try await model.applyMigration(plan) { step in
                    Task { @MainActor in status.step = step }
                }
                finished = true
            } catch {
                let message = error is CancellationError ? UI.interrupted : error.localizedDescription
                failure = status.step == .exchange ? message + UI.accessHint : message
                progress = MigrationProgress()
            }
        }
    }
}
