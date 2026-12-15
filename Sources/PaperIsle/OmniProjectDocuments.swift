import SwiftUI
import IsleCore
import OSLog

private enum ProjectDocumentLayout {
    static let search = "搜索标题、知识库或标签以关联文档"
    static let filter = "筛选已关联文档"
    static let clear = "清除搜索"
    static let invalid = "项目文档搜索词"
    static let missing = "文档暂不可用"
    static let disconnected = "知识库未挂载或文档已移除"
    static let link = "关联到项目", unlink = "解除关联"
    static let unlinkHint = "仅解除手动关联，保留任务来源和原文"
    static let help = "选择具体项目可手动关联文档。"
    static let bindHelp = "在上方搜索已加载的文档，或通过任务原文自动关联。"
    static let noLinks = "还没有关联文档", noResults = "没有匹配的文档"
    static let retry = "可按标题、知识库名称或文档标签搜索。"
    static let failed = "无法显示文档"
    static let project = "项目", task = "任务"
    static let more = "显示更多"
    static let symbol = "doc.text", magnifier = "magnifyingglass", clearIcon = "xmark.circle.fill"
    static let warning = "exclamationmark.circle"
    static let separator = " · "
    static let height: CGFloat = 52
    static let pageSize = QuickOpenPolicy.rowLimit
    static let log = Logger(subsystem: Policy.subsystem, category: "project-documents")
    static func count(_ total: Int) -> String { "\(total) 篇" }
    static func source(_ type: String, _ name: String?, _ count: Int) -> String? {
        guard let name else { return nil }
        return type + separator + name + (count > 1 ? " 等 \(count) 项" : "")
    }
}

/// All-project and folder selections aggregate only linked documents. A single
/// selected project can also search unlinked documents, without reading bodies.
struct OmniProjectDocumentPage: Sendable {
    private typealias Layout = ProjectDocumentLayout

    struct Source: Sendable {
        var project: String?
        var task: String?
        var projects = 0, tasks = 0
        var origins = Set<PlanOrigin>()

        var description: String {
            let labels = PlanOrigin.allCases.filter(origins.contains).map(\.label)
            let origin = labels.isEmpty ? nil : labels.joined(separator: Layout.separator)
            return [Layout.source(Layout.project, project, projects), origin, Layout.source(Layout.task, task, tasks)]
                .compactMap { $0 }.joined(separator: Layout.separator)
        }
    }

    struct Row: Identifiable, Sendable {
        let id: EntryKey
        let title: String
        let location: String
        let source: Source
        let available: Bool
    }

    let rows: [Row]

    init(projectIDs: [String], editable: String?, catalog: OmniCatalog, documents: [String: [EntryKey]],
         items: [PlanItem], shelves: [Shelf], indexes: [UUID: LibraryIndex], query: String,
         sources filter: CustomerSources = .omni, projectFolderID: String? = nil) throws {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, Layout.invalid, limit: PlannerLayout.filterLimit)
        guard projectIDs.count <= OmniCatalog.maxProjects, items.count <= PlanPolicy.maxItems,
              editable.map({ projectIDs == [$0] }) ?? true else { throw PlanArchivePolicy.stale }
        try catalog.validate(items: items)
        // The project sheet can search unlinked documents. Require its
        // original folder to still contain this exact project after a refresh.
        if projectFolderID != nil || (editable != nil && filter == .all) {
            guard let projectFolderID, let editable,
                  try OmniFolderIndex(catalog: catalog).projectIDs(in: projectFolderID)?.contains(editable) == true
            else { throw PlanArchivePolicy.stale }
        }
        let scope = Set(projectIDs)
        let projects = catalog.projects.filter { scope.contains($0.id) }
        guard scope.count == projectIDs.count, projects.count == scope.count else { throw PlanArchivePolicy.stale }
        let term = query.clean
        let includeUnlinked = editable != nil && !term.isEmpty
        var sources = [EntryKey: Source](), order = [EntryKey]()
        for project in projects {
            try Task.checkCancellation()
            for key in documents[project.id] ?? [] {
                if sources[key] == nil { order.append(key) }
                var source = sources[key] ?? Source()
                source.project = source.project ?? project.name
                source.projects += 1
                sources[key] = source
            }
        }
        var identities = Set<UUID>()
        for item in items where filter.includes(item.origin) && !item.missing {
            try Task.checkCancellation()
            guard let id = item.project?.id, scope.contains(id), let key = item.key else { continue }
            try item.validate()
            guard identities.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            if sources[key] == nil { order.append(key) }
            var source = sources[key] ?? Source()
            source.task = source.task ?? item.title
            source.tasks += 1
            if filter == .all { source.origins.insert(item.origin) }
            sources[key] = source
        }

        var results = [Row](), seen = Set<EntryKey>()
        for shelf in shelves where includeUnlinked || !sources.isEmpty {
            let library = shelf.displayName
            let libraryMatch = term.isEmpty || library.localizedCaseInsensitiveContains(term)
            for document in shelf.library.documents {
                try Task.checkCancellation()
                if !includeUnlinked && sources.isEmpty { break }
                let key = EntryKey(library: shelf.id, document: document.id)
                let source = sources.removeValue(forKey: key)
                guard source != nil || includeUnlinked,
                      libraryMatch || document.title.localizedCaseInsensitiveContains(term) ||
                        document.tags.contains(where: { $0.localizedCaseInsensitiveContains(term) }),
                      seen.insert(key).inserted else { continue }
                let path = indexes[shelf.id]?.compactPath(to: document.folderID) ?? ""
                let location = path.isEmpty ? library : library + QuickOpenPolicy.breadcrumb + path
                results.append(Row(id: key, title: document.title, location: location,
                                   source: source ?? Source(), available: true))
            }
        }
        if term.isEmpty {
            for key in order {
                try Task.checkCancellation()
                guard let source = sources[key] else { continue }
                let title = Layout.missing + Layout.separator + QuickOpenTarget.document(key).identifier
                results.append(Row(id: key, title: title, location: Layout.disconnected, source: source, available: false))
            }
        }
        rows = results
    }
}

struct OmniProjectDocuments: View {
    private typealias Layout = ProjectDocumentLayout
    private typealias Row = OmniProjectDocumentPage.Row
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let projectIDs: [String]
    let editableProject: String?
    var sources: CustomerSources = .omni
    var projectFolderID: String? = nil

    private struct Request: Equatable, Sendable {
        let projects: [String]
        let editable: String?
        let sources: CustomerSources
        let projectFolderID: String?
        let version: UUID
        let revisions: [CustomerWorkbenchDocuments.Revision]
        let query: String
    }

    @UIState private var query = ""
    @UIState private var rendered: Request?
    @UIState private var rows = [Row]()
    @UIState private var issue: String?
    @UIState private var error: String?
    @UIState private var limit = Layout.pageSize
    @UIState private var hovered: EntryKey?

    private var request: Request {
        Request(projects: projectIDs, editable: editableProject, sources: sources, projectFolderID: projectFolderID,
                version: store.generation,
                revisions: model.shelves.map(CustomerWorkbenchDocuments.Revision.init), query: query)
    }

    var body: some View {
        let input = request
        VStack(spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.interval) {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: Layout.magnifier).foregroundStyle(Ink.secondary)
                    TextField(editableProject == nil ? Layout.filter : Layout.search, text: $query)
                        .textFieldStyle(.plain)
                    if !query.isEmpty { IconButton(Layout.clearIcon, Layout.clear) { query = "" } }
                }
                .padding(.leading, MistLayout.interval).frame(height: PlannerLayout.stripHeight)
                .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                if rendered == input, issue == nil {
                    Text(Layout.count(rows.count)).font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red).lineLimit(2).help(error) }
            Group {
                if rendered != input {
                    ProgressView().controlSize(.small)
                } else if let issue {
                    BlankState(symbol: Layout.warning, title: Layout.failed, detail: issue)
                } else if rows.isEmpty {
                    let empty = query.clean.isEmpty
                    BlankState(symbol: Layout.symbol, title: empty ? Layout.noLinks : Layout.noResults,
                               detail: empty ? (editableProject == nil ? Layout.help : Layout.bindHelp) : Layout.retry)
                } else {
                    ScrollView {
                        LazyVStack(spacing: MistLayout.compact) {
                            ForEach(rows.prefix(limit)) { row in line(row, input: input) }
                            if rows.count > limit { Button(Layout.more) { limit += Layout.pageSize } }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(Ink.primary)
        .task(id: input) { await load(input) }
        .onChange(of: projectIDs) { query = "" }
        .onChange(of: editableProject) { query = "" }
    }

    private func line(_ row: Row, input: Request) -> some View {
        let manual = row.source.projects > .zero
        let subtitle = [row.location, row.source.description].filter { !$0.isEmpty }.joined(separator: Layout.separator)
        return HStack(spacing: MistLayout.interval) {
            Button {
                do {
                    guard rendered == input, input == request else { throw PlanArchivePolicy.stale }
                    try row.reveal(in: model, store: store, version: input.version, revisions: input.revisions)
                } catch { self.error = error.localizedDescription }
            } label: {
                HStack(spacing: MistLayout.interval) {
                    Image(systemName: row.available ? Layout.symbol : Layout.warning).foregroundStyle(Ink.secondary)
                    VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                        Text(verbatim: row.title).foregroundStyle(row.available ? Ink.primary : Ink.secondary)
                        Text(verbatim: subtitle).font(.caption).foregroundStyle(Ink.secondary).truncationMode(.middle)
                    }
                    Spacer(minLength: .zero)
                }.lineLimit(1).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!row.available)
            .help(row.title + Layout.separator + subtitle)
            if let project = input.editable {
                Button(manual ? Layout.unlink : Layout.link) {
                    do {
                        guard model.omniEnabled, !model.inProgress, input == request else { throw PlanArchivePolicy.stale }
                        try store.setProjectDocument(row.id, projectID: project, linked: !manual, version: input.version)
                    } catch { self.error = error.localizedDescription }
                }
                .fixedSize().buttonStyle(.plain).foregroundStyle(manual ? Ink.secondary : Ink.accent)
                .help(manual ? Layout.unlinkHint : Layout.link)
            }
        }
        .padding(.horizontal, MistLayout.interval).frame(height: Layout.height)
        .background(hovered == row.id ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .onHover { inside in hovered = inside ? row.id : nil }
    }

    private func load(_ input: Request) async {
        guard let catalog = store.catalog else {
            issue = PlanArchivePolicy.stale.message
            rows = []
            rendered = input
            return
        }
        let items = store.items, documents = store.projectDocuments, shelves = model.shelves, indexes = model.indexes
        let work = Task.detached(priority: .userInitiated) {
            if !input.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            return try OmniProjectDocumentPage(projectIDs: input.projects, editable: input.editable, catalog: catalog,
                                               documents: documents, items: items, shelves: shelves, indexes: indexes,
                                               query: input.query, sources: input.sources, projectFolderID: input.projectFolderID)
        }
        do {
            let page = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, request == input else { return }
            rows = page.rows
            issue = nil
            Layout.log.debug("Prepared project documents, mixed=\(input.sources == .all), count \(rows.count, privacy: .public)")
        } catch is CancellationError { return } catch {
            guard !Task.isCancelled, request == input else { return }
            issue = error.localizedDescription
            rows = []
            Layout.log.error("Rejected project document query")
        }
        error = nil
        rendered = input
        hovered = nil
        limit = Layout.pageSize
    }
}
