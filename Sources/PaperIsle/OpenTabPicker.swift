import SwiftUI
import IsleCore

private enum OpenTabLayout {
    static let title = "已打开的标签", history = "浏览历史", placeholder = "搜索标签标题、知识库或文件夹路径"
    static let empty = "没有打开的标签", noMatch = "未找到匹配的标签", unavailable = "位置不可用"
    static let invalid = "请使用单行关键词，最多 \(Policy.maxQuery) 个字、\(QuickOpenPolicy.termLimit) 个词。"
    static let search = "magnifyingglass", checked = "checkmark", file = "doc.text", modified = "circle.fill"
    static let width: CGFloat = 360, height: CGFloat = 48, rows = 7
    static let padding: CGFloat = 12, gap: CGFloat = 8, spacing: CGFloat = 2, radius: CGFloat = 6
}

enum OpenTabSearch {
    struct Row: Identifiable {
        let id: UUID
        let session: EditorSession
        let title: String
        let location: String
        var disambiguation: String?
    }

    /// Only index the presentation of the open sessions. No document bodies,
    /// closed history, or physical mount paths participate in a search.
    @MainActor
    static func rows(_ query: String, tabs: [EditorSession], shelves: [Shelf],
                     indexes: [UUID: LibraryIndex]) -> [Row]? {
        guard query.utf8.count <= ReadingPolicy.maxQueryBytes, query.count <= Policy.maxQuery,
              query.rangeOfCharacter(from: .controlCharacters) == nil,
              query.rangeOfCharacter(from: .newlines) == nil else { return nil }
        let parts = query.split { $0.isWhitespace || $0 == QuickOpenPolicy.pathSeparator }
        guard parts.count <= QuickOpenPolicy.termLimit else { return nil }
        let terms = parts.map { Organization.key(String($0)) }
        let separator = QuickOpenPolicy.breadcrumb
        var matches = [Row]()
        var first = [String: Int]()
        for tab in tabs {
            let title = tab.tabName
            let location = path(tab, shelves: shelves, indexes: indexes)
            let name = Organization.key(location + separator + title)
            guard terms.allSatisfy({ name.contains($0) }) else { continue }
            var row = Row(id: tab.id, session: tab, title: title, location: location)
            if let index = first[name] {
                let previous = matches[index].session
                matches[index].disambiguation = QuickOpenTarget.document(previous.key).identifier
                row.disambiguation = QuickOpenTarget.document(tab.key).identifier
            } else { first[name] = matches.count }
            matches.append(row)
        }
        return matches
    }

    @MainActor
    private static func path(_ tab: EditorSession, shelves: [Shelf], indexes: [UUID: LibraryIndex]) -> String {
        guard let shelf = shelves.first(where: { $0.id == tab.key.library }),
              tab.reading?.belongs(to: shelf) ?? (shelf.mode.writable && tab.acceptsCommandTarget(shelf.library))
        else { return OpenTabLayout.unavailable }
        guard let folder = tab.input.folderID else { return shelf.displayName }
        let separator = QuickOpenPolicy.breadcrumb
        guard let index = indexes[shelf.id], index.matches(shelf.library), index.byID[folder] != nil else {
            return shelf.displayName + separator + OpenTabLayout.unavailable
        }
        return ([shelf.displayName] + index.path(to: folder).map(\.name)).joined(separator: separator)
    }
}

struct OpenTabPicker: View {
    private typealias Style = OpenTabLayout
    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @UIState private var query = ""
    @UIState private var cursor: UUID?

    var body: some View {
        let result = OpenTabSearch.rows(query, tabs: model.editorTabs, shelves: model.shelves, indexes: model.indexes)
        let rows = result ?? []
        let current = rows.first(where: { $0.id == cursor }) ?? rows.first
        VStack(alignment: .leading, spacing: Style.gap) {
            HStack {
                Text(Style.title).font(.headline)
                Spacer()
                Menu(Style.history) { BrowseTrailButtons(model: model) }
                    .menuStyle(.borderlessButton).fixedSize()
            }
            HStack {
                Image(systemName: Style.search).foregroundStyle(Ink.secondary)
                TextField(Style.placeholder, text: $query)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit { if let current { choose(current) } }
                    .onKeyPress(.downArrow) { move(TabPolicy.next, from: current?.id, in: rows) }
                    .onKeyPress(.upArrow) { move(TabPolicy.previous, from: current?.id, in: rows) }
            }
            Divider()
            if rows.isEmpty {
                Text(result == nil ? Style.invalid : (model.editorTabs.isEmpty ? Style.empty : Style.noMatch))
                    .foregroundStyle(Ink.secondary).frame(minHeight: Style.height)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: .zero) {
                            ForEach(rows) { row in
                                button(row, highlighted: current?.id == row.id).id(row.id)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(Style.rows, rows.count)) * Style.height)
                    .onChange(of: current?.id, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
            if !model.recentlyClosed.items.isEmpty {
                Divider()
                Button(ClosedEditors.label) {
                    dismiss()
                    model.reopenEditor()
                }.disabled(!model.canReopenEditor)
            }
        }
        .padding(Style.padding).frame(width: Style.width)
        .onAppear { focused = true; cursor = model.activeEditorID }
        .onChange(of: query) { _, _ in cursor = nil }
        .onChange(of: model.activeEditorID) { _, _ in dismiss() }
        .onExitCommand { dismiss() }
    }

    private func button(_ row: OpenTabSearch.Row, highlighted: Bool) -> some View {
        let pinned = model.tabState.pinned.contains(row.id)
        let selected = model.activeEditorID == row.id
        let symbol = row.session.isReadOnly ? ReadOnlyTabPolicy.symbol :
            (row.session.needsDecision ? Style.modified : Style.file)
        return Button { choose(row) } label: {
            HStack(spacing: Style.gap) {
                Image(systemName: symbol).foregroundStyle(Ink.secondary)
                VStack(alignment: .leading, spacing: Style.spacing) {
                    Text(row.title).lineLimit(1).truncationMode(.middle)
                    HStack {
                        Text(row.location).lineLimit(1).truncationMode(.middle)
                        if let suffix = row.disambiguation { Text(suffix).fixedSize() }
                    }.font(.caption).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                if pinned {
                    Image(systemName: TabManagementPolicy.pinIcon).foregroundStyle(Ink.accent)
                        .accessibilityLabel(TabManagementPolicy.pinned)
                }
                if selected { Image(systemName: Style.checked).foregroundStyle(Ink.accent) }
            }
            .padding(.horizontal, Style.gap).frame(height: Style.height)
            .background(highlighted ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: Style.radius))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help(row.location + QuickOpenPolicy.breadcrumb + row.title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onHover { if $0 { cursor = row.id } }
    }

    private func move(_ step: Int, from id: UUID?, in rows: [OpenTabSearch.Row]) -> KeyPress.Result {
        guard (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true,
              let index = rows.firstIndex(where: { $0.id == id }) else { return .ignored }
        let next = index + step
        if rows.indices.contains(next) { cursor = rows[next].id }
        return .handled
    }

    private func choose(_ row: OpenTabSearch.Row) {
        guard model.editorTabs.contains(where: { $0 === row.session }),
              model.panel == nil, model.canSwitchEditor else { return }
        dismiss()
        model.activateEditor(row.id)
    }
}
