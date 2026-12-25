import SwiftUI
import OSLog
import IsleCore
import IsleStorage

struct PublicationSheet: View {
    private enum Layout {
        static let width: CGFloat = 656
        static let height: CGFloat = 486
        static let margin: CGFloat = 22
        static let gap: CGFloat = 12
        static let inset: CGFloat = 8
        static let icon: CGFloat = 16
        static let rowHeight: CGFloat = 30
        static let radius: CGFloat = 6
        static let pathLines = 1
        static let nameLimit: CGFloat = 315
        static let directoryPrompt = "选择或新建一个空文件夹。纸屿将在这里发布共享知识库。"
        static let privacy = "有读取权限的人可查看正文、完整原件、标签、属性、链接文字、目录简介和维护人。个人收藏、摘录和阅读记录留在本机。"
        static let stale = "发布范围或来源发生变化，请关闭窗口后重新检查。"
    }

    private struct Review {
        let plan: PublicationPlan
        let summary: PublicationPreview
    }

    @ObservedObject var model: Workspace
    let shelf: Shelf
    let folderID: UUID?
    @Environment(\.dismiss) private var dismiss
    @UIState private var selected: URL?
    @UIState private var request = UUID()
    @UIState private var review: Review?
    @UIState private var issue: String?
    @UIState private var scanning = false
    @UIState private var confirming = false
    @UIState private var saving = false

    private var record: PublicationRecord? { model.publication(for: shelf.id, folderID: folderID) }
    private var destination: URL? { record?.destination ?? selected }
    private var busy: Bool { scanning || saving || model.inProgress }
    private var scope: String {
        guard let folderID else { return shelf.displayName + "（整库）" }
        let path = model.indexes[shelf.id]?.compactPath(to: folderID)
        return shelf.displayName + " / " + (path ?? shelf.library.folderPath(folderID)) + "（含全部子目录）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(record == nil ? "发布到共享文件夹" : "更新已发布的知识库").font(.title2.weight(.semibold))
                Spacer()
                if destination != nil {
                    Button("重新检查") { rescan() }.disabled(busy)
                }
            }
            location("范围", value: scope)
            HStack {
                location("目标", value: destination?.path ?? "尚未选择")
                Spacer()
                if record == nil {
                    Button(selected == nil ? "选择空文件夹…" : "更改位置…") { choose() }.disabled(busy)
                }
            }
            content
            Text(Layout.privacy).font(.callout).foregroundStyle(Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                if let review {
                    let next = review.plan.preview
                    let size = ByteCountFormatter.string(fromByteCount: Int64(review.plan.bytes), countStyle: .binary)
                    Text("发布后 \(next.documents.count) 篇文档 · \(next.folders.count) 个文件夹 · \(review.summary.originals) 份原件 · \(size)")
                        .font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if let review, review.summary.canPublish {
                    Button(review.plan.previous == nil ? "发布…" : "更新发布…") { confirming = true }
                        .disabled(busy)
                }
            }
        }
        .padding(Layout.margin).frame(width: Layout.width, height: Layout.height)
        .disabled(saving).interactiveDismissDisabled(saving)
        .task(id: request) { await inspect(request) }
        .alert("确认发布到共享文件夹", isPresented: $confirming, presenting: review) { item in
            Button("取消", role: .cancel) {}
            Button("确认发布", role: item.summary.shouldWarn ? .destructive : nil) { publish(item) }
        } message: { item in
            let shared = item.plan.preview
            let detail = item.summary.shouldWarn
                ? "共享库将移除 \(item.summary.removals) 项内容，\(item.summary.retiredOriginals) 份原件将不再包含在库中。原库保持不变。"
                : "将写入 \(shared.documents.count) 篇文档和 \(item.summary.originals) 份原件。后续修改需再次手动发布。"
            Text("「\(shared.name)」\n\(shared.root.path)\n\n\(detail)")
        }
    }

    private func location(_ label: String, value: String) -> some View {
        HStack(spacing: Layout.gap) {
            Text(label).foregroundStyle(Ink.secondary)
            Text(value).lineLimit(Layout.pathLines).truncationMode(.middle).help(value).textSelection(.enabled)
        }
    }

    @ViewBuilder private var content: some View {
        if scanning {
            ProgressView("正在检查原库和共享文件夹…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let issue {
            BlankState(symbol: "exclamationmark.triangle", title: "需要重新检查", detail: issue)
                .textSelection(.enabled).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let review {
            changes(review.summary)
        } else {
            BlankState(symbol: "folder.badge.person.crop", title: "为共享库指定一个空文件夹",
                       detail: "发布后，同事可在纸屿里只读挂载这个文件夹。\n原库的修改需再次手动发布，同事刷新即可查看。")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func changes(_ summary: PublicationPreview) -> some View {
        if summary.rows.isEmpty {
            let fresh = summary.canPublish
            BlankState(symbol: fresh ? "folder" : "checkmark.circle",
                       title: fresh ? "将发布一个空知识库" : "共享库已是最新",
                       detail: fresh ? "以后可在同一位置发布新内容。" : "文档、目录和库名均无变化，无需再次发布。")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: .zero) {
                HStack(spacing: Layout.gap) {
                    Text("新增 \(summary.additions)")
                    Text("修改 \(summary.modifications)")
                    Text("移除 \(summary.removals)").foregroundStyle(summary.removals > 0 ? Ink.accent : Ink.secondary)
                    Spacer()
                    if summary.retiredOriginals > 0 {
                        Text("移除原件 \(summary.retiredOriginals) 份").foregroundStyle(Ink.accent)
                    }
                }
                .font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                .padding(.horizontal, Layout.gap).frame(height: Layout.rowHeight).background(Ink.chrome)
                Divider()
                ScrollView {
                    LazyVStack(spacing: .zero) {
                        ForEach(summary.rows) { row in
                            HStack(spacing: Layout.inset) {
                                Text(row.kind.rawValue).foregroundStyle(row.kind == .removed ? Ink.accent : Ink.secondary)
                                Image(systemName: row.symbol).foregroundStyle(Ink.secondary).frame(width: Layout.icon)
                                Text(row.name).lineLimit(Layout.pathLines).help(row.name)
                                if let old = row.previousName {
                                    Text("原名「\(old)」").font(.caption).foregroundStyle(Ink.secondary)
                                        .lineLimit(Layout.pathLines).help(old)
                                }
                                Spacer()
                                Text(row.path).font(.caption).foregroundStyle(Ink.secondary).lineLimit(Layout.pathLines)
                                    .truncationMode(.middle).frame(maxWidth: Layout.nameLimit, alignment: .trailing)
                                    .help(row.path)
                            }.frame(height: Layout.rowHeight)
                        }
                    }.padding(.horizontal, Layout.gap)
                }.frame(maxHeight: .infinity)
            }.background(Ink.sheet).clipShape(RoundedRectangle(cornerRadius: Layout.radius))
                .overlay { RoundedRectangle(cornerRadius: Layout.radius).strokeBorder(Ink.edge) }
        }
    }

    private func choose() {
        guard !busy, record == nil, let url = FilePanels.directory(Layout.directoryPrompt, action: "预览发布") else { return }
        selected = url
        rescan()
    }

    private func rescan() {
        review = nil
        issue = nil
        scanning = true
        request = UUID()
    }

    @MainActor private func inspect(_ token: UUID) async {
        guard let destination else { scanning = false; return }
        scanning = true
        defer { if token == request { scanning = false } }
        do {
            let plan = try await model.preparePublication(shelf, folderID: folderID, to: destination)
            try Task.checkCancellation()
            let summary = try await Task.detached(priority: .userInitiated) {
                try PublicationPreview(previous: plan.previous, next: plan.preview)
            }.value
            guard token == request, !Task.isCancelled else { return }
            review = Review(plan: plan, summary: summary)
            PublicationPolicy.log.info("Review added=\(summary.additions, privacy: .public) modified=\(summary.modifications, privacy: .public) removed=\(summary.removals, privacy: .public)")
        } catch {
            guard token == request, !Task.isCancelled else { return }
            review = nil
            issue = error.localizedDescription
        }
    }

    private func publish(_ item: Review) {
        guard !busy, review?.plan.preview.revision == item.plan.preview.revision, item.summary.canPublish else { return }
        guard item.plan.folderID == folderID, item.plan.source.id == shelf.id,
              item.plan.source.revision == shelf.library.revision,
              item.plan.preview.root.standardizedFileURL.path == destination?.standardizedFileURL.path else {
            review = nil
            issue = Layout.stale
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await model.commitPublication(item.plan)
            } catch {
                review = nil
                issue = error.localizedDescription
            }
        }
    }
}

private extension PublicationPreview.Row {
    var symbol: String {
        switch id {
        case .document: return "doc"
        case .folder: return "folder"
        case .library: return "books.vertical"
        }
    }
}
