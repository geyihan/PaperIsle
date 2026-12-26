import SwiftUI
import IsleCore

enum WritingSidebarStyle {
    static let toggle = "写作目录", symbol = "sidebar.left", close = "xmark", locate = "scope"
    static let locateHint = "定位当前笔记", search = "搜索标题、正文和草稿", create = "在此新建笔记"
    static let folder = "folder", library = "books.vertical", opened = "doc.text.fill", note = "doc.text"
    static let draft = "square.and.pencil", add = "plus", expand = "chevron.right", collapse = "chevron.down"
    static let gap: CGFloat = 6, inset: CGFloat = 10, line: CGFloat = 29
    static let indent: CGFloat = 12, levelCap = 7, icon: CGFloat = 15, rule: CGFloat = 1
    static let idle = "没有找到匹配笔记"
    static let limit = "最多显示 \(QuickOpenPolicy.rowLimit) 条，标题匹配优先"
    static let invalid = "请输入 \(WritingSearch.maxQuery) 字以内的单行关键词"
}

struct WritingSidebar: View {
    @ObservedObject var model: Workspace
    let active: EditorSession
    @UIState private var query = ""
    @UIState private var expanded = Set<Scope>()
    private typealias Style = WritingSidebarStyle

    var body: some View {
        VStack(alignment: .leading, spacing: Style.gap) {
            HStack {
                Text(Style.toggle).font(.headline)
                Spacer()
                IconButton(Style.locate, Style.locateHint) { reveal.toggle() }
                IconButton(Style.close, "关闭写作目录") {
                    if model.editors.directoryPopover { model.editors.directoryPopover = false }
                    else { model.editors.showsWritingSidebar = false }
                }
            }.padding(.horizontal, Style.inset)
            TextField(Style.search, text: $query).textFieldStyle(.roundedBorder)
                .padding(.horizontal, Style.inset)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: .zero) {
                        if query.clean.isEmpty {
                            ForEach(model.writingTree(expanded: expanded)) { node in
                                row(node)
                            }
                        } else {
                            WritingMatches(model: model, active: active, query: query)
                        }
                    }.padding(.horizontal, Style.gap)
                }
                .onChange(of: active.id, initial: true) { _, _ in
                    expose(active, proxy: proxy)
                }
                .onChange(of: reveal) { _, _ in
                    query = ""
                    expose(active, proxy: proxy)
                }
            }
        }
        .padding(.vertical, Style.inset)
        .background(Ink.sheet)
        .overlay(alignment: .trailing) { Rectangle().fill(Ink.edge).frame(width: Style.rule) }
        .disabled(model.inProgress)
    }

    @UIState private var reveal = false

    private func expose(_ tab: EditorSession, proxy: ScrollViewProxy) {
        let id = tab.key.library
        expanded.insert(.library(id))
        for folder in model.indexes[id]?.path(to: tab.input.folderID) ?? [] {
            expanded.insert(.folder(id, folder.id))
        }
        Task { @MainActor in
            await Task.yield()
            guard query.clean.isEmpty, tab === model.activeEditor else { return }
            proxy.scrollTo(WritingTarget.tab(tab.id), anchor: .center)
        }
    }

    @ViewBuilder private func row(_ node: WritingNode) -> some View {
        Group {
            if case let .place(mount, folder) = node.id {
                let place = Scope.place(mount.id, folder)
                let open = expanded.contains(place)
                let icon = model.placeIcon(place, defaultSymbol: folder == nil ? Style.library : Style.folder,
                                           defaultTint: Ink.secondary)
                HStack(spacing: Style.gap) {
                    Button {
                        if open { expanded.remove(place) } else { expanded.insert(place) }
                    } label: {
                        HStack(spacing: Style.gap) {
                            Image(systemName: open ? Style.collapse : Style.expand).font(.caption)
                            Image(systemName: icon.symbol).foregroundStyle(icon.tint).frame(width: Style.icon)
                            Text(node.title).lineLimit(1).fontWeight(folder == nil ? .semibold : .regular)
                        }.frame(maxWidth: .infinity, minHeight: Style.line, alignment: .leading)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).help(node.title)
                        .accessibilityLabel((open ? "收起" : "展开") + node.title)
                    if mount.mode.writable {
                        IconButton(Style.add, Style.create + " · " + node.title) { model.openWritingTarget(node.id) }
                    }
                }
            } else if case let .tab(id) = node.id, let tab = model.editorTabs.first(where: { $0.id == id }) {
                WritingLiveRow(model: model, tab: tab)
            } else {
                WritingButton(model: model, node: node)
            }
        }
        .frame(minHeight: Style.line)
        .padding(.leading, CGFloat(min(node.level, Style.levelCap)) * Style.indent)
        .id(node.id)
    }
}

private struct WritingLiveRow: View {
    let model: Workspace
    @ObservedObject var tab: EditorSession
    var body: some View {
        WritingButton(model: model, node: .init(.tab(tab.id), tab.tabName))
    }
}

private struct WritingButton: View {
    @ObservedObject var model: Workspace
    let node: WritingNode
    private typealias Style = WritingSidebarStyle
    private var selected: Bool { model.activeEditorID.map { node.id == .tab($0) } == true }
    private var symbol: String {
        switch node.id {
        case .draft: return Style.draft
        case .tab: return Style.opened
        default: return Style.note
        }
    }

    var body: some View {
        Button { model.openWritingTarget(node.id) } label: {
            HStack(spacing: Style.gap) {
                Image(systemName: symbol).frame(width: Style.icon)
                VStack(alignment: .leading, spacing: .zero) {
                    Text(node.title).lineLimit(1)
                    if !node.location.isEmpty {
                        Text(node.location).lineLimit(1).truncationMode(.middle)
                            .font(.caption).foregroundStyle(Ink.secondary)
                    }
                }
            }
            .padding(.horizontal, Style.gap)
            .padding(.vertical, Style.gap)
            .frame(maxWidth: .infinity, minHeight: Style.line, alignment: .leading)
            .foregroundStyle(selected ? Ink.accent : Ink.primary)
            .background(selected ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: Style.gap))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help(node.title).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct WritingMatches: View {
    @ObservedObject var model: Workspace
    @ObservedObject var active: EditorSession
    let query: String
    private typealias Style = WritingSidebarStyle
    @UIState private var hits = [WritingNode]()
    @UIState private var message: String?

    // Re-run only when searchable content changes. In particular, the editor can
    // remain focused and continue composing text while this sidebar is open.
    private struct Request: Equatable {
        struct LibraryStamp: Equatable {
            let mount: Mount
            let revision: UUID
        }

        let query: String
        let tab: UUID
        let title: String
        let body: String
        let library: UUID
        let folder: UUID?
        let order: UUID
        let revisions: [LibraryStamp]
        let drafts: [UUID: Date]
    }

    private var request: Request {
        Request(query: query, tab: active.id, title: active.input.title, body: active.input.body,
                library: active.input.libraryID, folder: active.input.folderID, order: model.tabState.orderVersion,
                revisions: model.shelves.map { .init(mount: $0.mount, revision: $0.library.revision) },
                drafts: Dictionary((model.drafts?.items ?? []).map { ($0.id, $0.updated) }, uniquingKeysWith: max))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            if let message { Text(message).font(.caption).foregroundStyle(Ink.secondary).padding(Style.gap) }
            ForEach(hits) { node in WritingButton(model: model, node: node) }
        }.task(id: request) {
            let input = request
            hits = []
            message = nil
            do { try await Task.sleep(for: QuickOpenPolicy.delay) } catch { return }
            guard !Task.isCancelled else { return }
            let source = WritingIndex(model)
            let task = Task.detached(priority: .userInitiated) { source.find(input.query) }
            let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled, input == request else { return }
            guard let result else { message = Style.invalid; return }
            hits = result
            message = result.isEmpty ? Style.idle : (result.count == QuickOpenPolicy.rowLimit ? Style.limit : nil)
        }
    }
}
