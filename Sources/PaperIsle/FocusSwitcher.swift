import SwiftUI
import IsleCore

enum FocusSelection {
    static func submitted(_ text: String, in entries: [Entry]) -> Entry? {
        guard !text.clean.isEmpty else { return nil }
        return try? matches(text, in: entries).first
    }

    static func matches(_ text: String, in entries: [Entry]) throws -> [Entry] {
        guard text.utf8.count <= ReadingPolicy.maxQueryBytes, text.count <= Policy.maxQuery,
              text.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("标题检索不能包含控制字符或超过 \(Policy.maxQuery) 字。")
        }
        let term = text.clean
        guard !term.isEmpty else { return entries }
        return entries.filter { $0.doc.title.localizedCaseInsensitiveContains(term) }
    }
}

struct FocusSwitcher: View {
    @ObservedObject var model: Workspace
    let entry: Entry
    @UIState private var visible = false

    var body: some View {
        Button { visible.toggle() } label: {
            HStack(spacing: BrowserLayout.gap) {
                Text(entry.doc.title).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("切换文档")
            .help(entry.libraryName + " / " + entry.doc.title + " · 在当前列表中切换文档")
            .popover(isPresented: $visible, arrowEdge: .bottom) {
                FocusDocuments(model: model, visible: $visible)
            }
    }
}

private struct FocusDocuments: View {
    private enum Layout {
        static let width: CGFloat = 355
        static let height: CGFloat = 362
        static let groupGap: CGFloat = 4
        static let inset: CGFloat = 12
        static let radius: CGFloat = 6
    }

    @ObservedObject var model: Workspace
    @Binding var visible: Bool
    @UIState private var filter = ""
    @FocusState private var searching: Bool

    var body: some View {
        let rows = try? FocusSelection.matches(filter, in: model.results)
        VStack(spacing: BrowserLayout.gap) {
            HStack {
                Text(model.scopeTitle).font(.headline).lineLimit(1)
                Spacer()
                Text("\(rows?.count ?? 0) 篇").monospacedDigit().foregroundStyle(.secondary)
            }
            TextField("在当前列表中按标题查找", text: $filter)
                .focused($searching)
                .onSubmit {
                    // Text can be committed before SwiftUI has redrawn the filtered list.
                    if let first = FocusSelection.submitted(filter, in: model.results) { select(first) }
                }
                .onExitCommand { visible = false }
            Divider()
            if let rows, !rows.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: Layout.groupGap) {
                            ForEach(rows) { entry in
                                row(entry).id(entry.id)
                            }
                        }
                    }
                    .onAppear { if let key = model.current { proxy.scrollTo(key, anchor: .center) } }
                    .onChange(of: filter) { _, _ in
                        if let first = rows.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                }
            } else {
                Text(rows == nil ? "搜索内容无效或超过 \(Policy.maxQuery) 字" : "当前列表中没有匹配的标题")
                    .foregroundStyle(.secondary).frame(maxHeight: .infinity)
            }
        }.padding(Layout.inset).frame(width: Layout.width, height: Layout.height)
            .onAppear { searching = true }
            .disabled(model.busySearching || model.inProgress)
    }

    private func row(_ entry: Entry) -> some View {
        let path = model.indexes[entry.library.id]?.compactPath(to: entry.doc.folderID) ?? ""
        let location = path.isEmpty ? entry.libraryName : entry.libraryName + " / " + path
        let selected = model.current == entry.id
        let excerpt = model.searchHit(for: entry.id)?.snippet ?? ""
        let context = excerpt.isEmpty ? entry.excerpt(for: "") : excerpt
        let tags = entry.doc.tags.map { "#" + $0 }.joined(separator: " ")
        let detail = [tags, context].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button { select(entry) } label: {
            HStack {
                VStack(alignment: .leading, spacing: Layout.groupGap) {
                    Text(entry.doc.title).fontWeight(.medium).lineLimit(1)
                    Text(location).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: BrowserLayout.gap)
                if selected { Image(systemName: "checkmark").foregroundStyle(Ink.accent) }
            }.padding(BrowserLayout.gap).contentShape(Rectangle())
                .background(selected ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: Layout.radius))
        }.buttonStyle(.plain).help(location + " / " + entry.doc.title + "\n" + detail)
    }

    private func select(_ entry: Entry) {
        guard !model.busySearching, !model.inProgress else { return }
        visible = false
        model.choose(entry.id)
    }
}
