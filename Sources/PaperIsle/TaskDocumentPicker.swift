import SwiftUI
import IsleCore
import OSLog

private enum TaskDocumentLayout {
    static let width: CGFloat = 462, height: CGFloat = 350
    static let line = 1, errorLines = 2
    static let search = "搜索标题、知识库、目录或 #标签"
    static let clear = "清除搜索", attach = "关联"
    static let empty = "尚无可关联的文档", emptyHint = "导入文档或挂载知识库后再试。"
    static let noMatch = "没有匹配的文档", retry = "用空格组合多个关键词，或输入目录路径。"
    static let failed = "无法搜索文档"
    static let stale = Problem("来源文档或知识库已变化，请重新选择文档。")
    static let searchIcon = "magnifyingglass", clearIcon = "xmark.circle.fill"
    static let docIcon = "doc.text", warningIcon = "exclamationmark.circle"
    static func count(_ page: QuickOpenPage) -> String {
        page.total > page.rows.count ? "共 \(page.total) 篇，显示前 \(page.rows.count) 篇" : "\(page.total) 篇文档"
    }
}

/// Search and selection share the same immutable library and plan revisions.
/// A later mount with a matching title cannot inherit a selection by name.
struct TaskDocumentSnapshot: Identifiable, Sendable {
    let version: UUID
    let shelves: [Shelf]
    let state: LocalState
    let indexes: [UUID: LibraryIndex]
    var id: UUID { version }

    func search(_ query: String) throws -> QuickOpenPage {
        try QuickOpenSearch.run(query, shelves: shelves, state: state, indexes: indexes, documentsOnly: true)
    }

    func resolve(_ target: QuickOpenTarget, in current: [Shelf]) throws -> Entry {
        guard case .document(let key) = target,
              let source = shelves.first(where: { $0.id == key.library }),
              let shelf = current.first(where: { $0.id == key.library }),
              shelf.mount == source.mount, shelf.library.revision == source.library.revision,
              let document = source.library.documents.first(where: { $0.id == key.document }),
              shelf.library.documents.contains(where: { $0.id == document.id && $0.modified == document.modified })
        else { throw TaskDocumentLayout.stale }
        return Entry(library: source.library, mode: source.mode, doc: document)
    }
}

struct TaskDocumentPicker: View {
    private typealias UI = TaskDocumentLayout
    let snapshot: TaskDocumentSnapshot
    let close: () -> Void
    let attach: (QuickOpenTarget) throws -> Void
    var excluding = Set<EntryKey>()
    var capacity = MaterialPolicy.perTask
    var collect: (([QuickOpenTarget]) throws -> Void)?
    @UIState private var chosen = [QuickOpenTarget]()
    @UIState private var query = ""
    @UIState private var loaded: String?
    @UIState private var page: QuickOpenPage?
    @UIState private var issue: String?
    @UIState private var failure: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: UI.searchIcon).foregroundStyle(Ink.secondary)
                TextField(UI.search, text: $query).textFieldStyle(.plain).focused($focused)
                if !query.isEmpty { IconButton(UI.clearIcon, UI.clear) { query = ""; focused = true } }
            }
            .padding(.leading, MistLayout.interval).frame(height: PlannerLayout.stripHeight)
            .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            Group {
                if loaded != query {
                    ProgressView().controlSize(.small)
                } else if let issue {
                    BlankState(symbol: UI.warningIcon, title: UI.failed, detail: issue)
                } else if let page, !page.rows.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: MistLayout.compact) {
                            ForEach(page.rows) { row in line(row, input: query) }
                        }
                    }.id(loaded)
                } else if query.clean.isEmpty {
                    BlankState(symbol: UI.docIcon, title: UI.empty, detail: UI.emptyHint)
                } else {
                    BlankState(symbol: UI.searchIcon, title: UI.noMatch, detail: UI.retry)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let failure {
                    Text(verbatim: failure).foregroundStyle(.red).lineLimit(UI.errorLines).help(failure)
                } else if loaded == query, let page {
                    Text(UI.count(page)).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                if let collect {
                    Button("添加所选（\(chosen.count)）") {
                        do { try collect(chosen) }
                        catch { failure = error.localizedDescription }
                    }.disabled(chosen.isEmpty || loaded != query || issue != nil)
                }
                Button(PlannerLayout.cancel, action: close).keyboardShortcut(.cancelAction)
            }.font(.callout)
        }
        .padding(PlannerLayout.gap).frame(width: UI.width, height: UI.height)
        .background(Ink.paper).foregroundStyle(Ink.primary)
        .onAppear { focused = true }
        .task(id: query) { await search(query) }
    }

    private func line(_ row: QuickOpenPage.Row, input: String) -> some View {
        let path = row.location + QuickOpenPolicy.breadcrumb + row.name
        return HStack(spacing: MistLayout.interval) {
            Image(systemName: UI.docIcon).foregroundStyle(Ink.secondary)
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                Text(verbatim: row.name).truncationMode(.middle)
                HStack(spacing: MistLayout.gap) {
                    Text(verbatim: row.location).truncationMode(.middle)
                    if let tag = row.tag { Text(verbatim: String(QuickOpenPolicy.tagPrefix) + tag) }
                    if let id = row.disambiguation { Text(verbatim: id).monospaced().fixedSize() }
                }
                .font(.caption).foregroundStyle(Ink.secondary)
            }.lineLimit(UI.line).help(path)
            Spacer(minLength: .zero)
            if collect != nil, case .document(let key) = row.id {
                Toggle(excluding.contains(key) ? "已关联" : "选择", isOn: Binding(
                    get: { excluding.contains(key) || chosen.contains(row.id) },
                    set: { value in
                        chosen.removeAll { $0 == row.id }
                        if value { chosen.append(row.id) }
                    })).toggleStyle(.checkbox).disabled(loaded != query || query != input || excluding.contains(key) ||
                        (!chosen.contains(row.id) && chosen.count >= capacity))
                    .fixedSize().accessibilityHint(path)
            } else {
                Button(UI.attach) {
                    guard loaded == input, query == input else { return }
                    do { try attach(row.id) }
                    catch { failure = error.localizedDescription }
                }
                .fixedSize().accessibilityHint(path)
            }
        }
        .padding(.horizontal, MistLayout.gap).frame(height: BrowserLayout.rowHeight)
    }

    private func search(_ input: String) async {
        failure = nil
        do {
            if !input.isEmpty { try await Task.sleep(for: QuickOpenPolicy.delay) }
            try Task.checkCancellation()
            let source = snapshot
            let work = Task.detached(priority: .userInitiated) { try source.search(input) }
            let result = try await withTaskCancellationHandler(operation: { try await work.value },
                                                              onCancel: { work.cancel() })
            guard !Task.isCancelled, query == input else { return }
            page = result
            issue = nil
            Desktop.log.debug("Task document search matched \(result.total, privacy: .public) documents")
        } catch {
            guard !Task.isCancelled, query == input else { return }
            page = nil
            issue = error.localizedDescription
            Desktop.log.info("Rejected task document search")
        }
        loaded = input
    }
}
