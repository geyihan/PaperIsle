import SwiftUI
import IsleCore
import IsleStorage

private enum AuditLayout {
    static let padding: CGFloat = 22
    static let gap: CGFloat = 12
    static let rowGap: CGFloat = 5
    static let listHeight: CGFloat = 235
    static let width: CGFloat = 630
    static let sectionHeight: CGFloat = 140
    static let pathLines = 2
    static let titleLimit = 3
    static let separator = " · "
}

@MainActor
private final class AuditSession: ObservableObject {
    @Published var check = UUID()
    @Published private(set) var progress: LibraryAudit.Progress?
    @Published private(set) var report: LibraryAudit?
    @Published private(set) var failure: String?

    var running: Bool { report == nil && failure == nil }

    func run(root: URL, expectedID: UUID?, revision: UUID?) async {
        let token = check
        progress = nil
        failure = nil
        report = nil
        let job = Task.detached(priority: .utility) { [weak self] in
            try LibraryAudit.inspect(at: root, expectedID: expectedID, revision: revision) { [weak self] update in
                Task { @MainActor [weak self] in
                    guard let self, self.check == token, self.running,
                          update.checked >= (self.progress?.checked ?? 0) else { return }
                    self.progress = update
                }
            }
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                              onCancel: { job.cancel() })
            guard token == check, !Task.isCancelled else { return }
            report = result
        } catch {
            guard token == check, !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }
}

struct AuditSheet: View {
    let root: URL
    let expectedID: UUID?
    let revision: UUID?
    @StateObject private var session = AuditSession()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: AuditLayout.gap) {
            Text("校验知识库文件").font(.title2.weight(.semibold))
            Text(root.path).lineLimit(AuditLayout.pathLines).truncationMode(.middle)
                .textSelection(.enabled).foregroundStyle(.secondary).help(root.path)
            Divider()
            if let report = session.report {
                summary(report)
                if !report.findings.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: AuditLayout.gap) {
                            ForEach(report.findings) { item in
                                finding(item)
                                Divider()
                            }
                        }
                    }.frame(height: AuditLayout.listHeight)
                }
            } else if let failure = session.failure {
                Label("校验未完成", systemImage: "exclamationmark.triangle").font(.headline)
                Text(failure).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("请核对目录、清单及读取权限。若当前库已更新，关闭窗口后刷新再查。")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: AuditLayout.gap) {
                    if let progress = session.progress, progress.total > 0 {
                        ProgressView(value: Double(progress.checked), total: Double(progress.total))
                        Text("已核对 \(progress.checked) / \(progress.total) 个文件").monospacedDigit()
                    } else {
                        ProgressView("正在校验清单与目录…").controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, minHeight: AuditLayout.sectionHeight)
            }
            Divider()
            Text("仅读取清单及其引用的文件，检查摘要、正文结构与原件格式。共用原件按路径计一次。未引用的文件、备份与本机索引不在范围内。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if !session.running { Button("重新校验") { session.check = UUID() } }
                Spacer()
                Button(session.running ? "取消校验" : "完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(AuditLayout.padding).frame(width: AuditLayout.width)
            .task(id: session.check) { await session.run(root: root, expectedID: expectedID, revision: revision) }
    }

    private func summary(_ report: LibraryAudit) -> some View {
        let clean = report.findings.isEmpty
        let size = ByteCountFormatter.string(fromByteCount: Int64(report.bytesRead), countStyle: .binary)
        return VStack(alignment: .leading, spacing: AuditLayout.rowGap) {
            Label(clean ? "清单与引用文件校验通过" : "\(report.findings.count) 个文件需要核对",
                  systemImage: clean ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.headline).foregroundStyle(clean ? Ink.primary : Ink.accent)
            Text("\(report.name) · 清单版本 \(report.schema) · \(report.documents) 篇正文 · \(report.originals) 份原件 · 已读 \(size)")
                .lineLimit(AuditLayout.pathLines).foregroundStyle(.secondary)
        }
    }

    private func finding(_ item: LibraryAudit.Finding) -> some View {
        VStack(alignment: .leading, spacing: AuditLayout.rowGap) {
            HStack {
                Text(item.name).font(.headline).lineLimit(1).truncationMode(.middle).help(item.name)
                Spacer()
                Text(item.reason.rawValue).foregroundStyle(Ink.accent)
            }
            if item.documents.count > 1 || item.documents.first != item.name {
                let titles = item.documents.prefix(AuditLayout.titleLimit).joined(separator: AuditLayout.separator)
                Text("涉及 \(item.documents.count) 篇 · " + titles).lineLimit(1)
            }
            Text(item.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(item.id).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).help(item.id)
                Spacer()
                Button("复制相对路径") { FilePanels.copy(item.id) }.buttonStyle(.link)
            }
        }.font(.callout)
    }
}
