import SwiftUI
import IsleCore

struct PublicationButton: View {
    @ObservedObject var model: Workspace
    let shelf: Shelf
    let folderID: UUID?
    var followsActiveTab = false

    var body: some View {
        let existing = model.publication(for: shelf.id, folderID: folderID) != nil
        let title = folderID == nil ? "发布整个知识库…" : "发布文件夹…"
        Button(existing ? "更新发布…" : title) {
            if followsActiveTab && !model.commandDestination.allowsPublication(of: shelf, folder: folderID) {
                model.rejectInvalidDestination()
                return
            }
            model.panel = .publication(shelf, folderID)
        }.disabled(!shelf.mode.writable || model.panel != nil || model.inProgress)
    }
}

struct PublicationsCenter: View {
    private enum Layout {
        static let width: CGFloat = 666
        static let height: CGFloat = 432
        static let inset: CGFloat = 18
        static let gap: CGFloat = 12
        static let line: CGFloat = 5
        static let unavailable = "原库未连接、不可写或原文件夹已移除"
    }

    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var removing: PublicationRecord?
    @UIState private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text("我的发布").font(.title2.weight(.semibold))
                Spacer()
                if let items = model.publications?.items {
                    Text("\(items.count) 个共享目录").foregroundStyle(Ink.secondary)
                }
            }
            Text("本机编辑后需手动更新发布。同事首次只读挂载共享文件夹，之后刷新即可查看变化。")
                .font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            contents.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let issue { Text(issue).foregroundStyle(Ink.accent).font(.callout).textSelection(.enabled) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(Layout.inset).frame(width: Layout.width, height: Layout.height)
        .alert("解除本机发布关联", isPresented: Binding(get: { removing != nil },
               set: { if !$0 { removing = nil } }), presenting: removing) { item in
            Button("取消", role: .cancel) {}
            Button("解除关联", role: .destructive) {
                do { try model.forgetPublication(item); issue = nil }
                catch { issue = error.localizedDescription }
            }
        } message: { item in
            Text("「\(item.name)」\n\(item.path)\n\n共享目录和原库都会保留，同事仍可读取已发布的内容。解除后无法继续更新这个目录，再次发布需要另选空文件夹。")
        }
    }

    @ViewBuilder private var contents: some View {
        if let store = model.publications {
            if store.items.isEmpty {
                BlankState(symbol: "folder", title: "暂无发布",
                           detail: "在侧栏右键点可编辑的知识库或文件夹，选择“发布整个知识库”或“发布文件夹”。")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Layout.gap) {
                        ForEach(store.items) { item in
                            row(item)
                            if item.id != store.items.last?.id { Divider() }
                        }
                    }
                }
            }
        } else {
            BlankState(symbol: "exclamationmark.triangle", title: "无法加载发布记录",
                       detail: PublicationPolicy.unavailable.message)
        }
    }

    private func row(_ item: PublicationRecord) -> some View {
        let source = model.publicationSource(item)
        return HStack(spacing: Layout.gap) {
            VStack(alignment: .leading, spacing: Layout.line) {
                HStack {
                    Text(item.name).font(.headline).lineLimit(1).help(item.name)
                    if item.pending {
                        Text("待核实").foregroundStyle(Ink.accent)
                    } else {
                        Text("\(item.documentCount) 篇 · \(item.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout).foregroundStyle(Ink.secondary).fixedSize()
                    }
                }
                if let source {
                    let branch = item.folderID.map { source.library.folderPath($0) } ?? "整库"
                    Text("来源　\(source.displayName) / \(branch)").lineLimit(1).truncationMode(.middle)
                } else {
                    Text(Layout.unavailable).foregroundStyle(Ink.accent)
                }
                Text(item.path).font(.callout).foregroundStyle(Ink.secondary)
                    .lineLimit(1).truncationMode(.middle).help(item.path).textSelection(.enabled)
            }
            Spacer(minLength: .zero)
            Button("检查更新…") {
                if let source { model.panel = .publication(source, item.folderID) }
            }.disabled(source == nil)
            Menu {
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([item.destination]) }
                Button("复制共享目录路径") { FilePanels.copy(item.path) }
                Divider()
                Button("解除关联…", role: .destructive) { removing = item }
            } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
                .help("发布操作").accessibilityLabel("发布操作")
        }.disabled(model.inProgress)
    }
}
