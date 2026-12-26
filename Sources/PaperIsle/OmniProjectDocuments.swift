import SwiftUI
import IsleCore
import OSLog

private enum ProjectDocumentLayout {
    static let search = "搜索标题、知识库或标签以关联文档"
    static let filter = CustomerMaterialUI.search
    static let clear = "清除搜索"
    static let invalid = "项目文档搜索词"
    static let missing = "文档暂不可用"
    static let disconnected = "知识库未挂载或文档已移除"
    static let link = "关联到项目", unlink = "解除关联"
    static let unlinkHint = "仅解除手动关联，保留任务来源和原文"
    static let help = "选择具体项目可手动关联文档。"
    static let bindHelp = "使用「跨库关联」查找文档，或通过任务关联资料。"
    static let noLinks = "还没有关联文档", noResults = "没有匹配的文档"
    static let retry = "检查搜索词、当前客户和来源范围。"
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

/// Scope is resolved before any text lookup. A separate manual picker can
/// search across libraries by metadata only, never by document contents.
struct OmniProjectDocumentPage: Sendable {
    private typealias Layout = ProjectDocumentLayout

    struct Source: Sendable {
        var shared = false
        var project: String?
        var task: String?
        var projects = 0, tasks = 0
        var origins = Set<PlanOrigin>()

        var description: String {
            let labels = PlanOrigin.allCases.filter(origins.contains).map(\.label)
            let origin = labels.isEmpty ? nil : labels.joined(separator: Layout.separator)
            return [shared ? CustomerMaterialUI.shared : nil, Layout.source(Layout.project, project, projects),
                    origin, Layout.source(Layout.task, task, tasks)]
                .compactMap { $0 }.joined(separator: Layout.separator)
        }
    }

    struct Row: Identifiable, Sendable {
        let id: EntryKey
        let title: String
        let location: String
        let source: Source
        let available: Bool
        var hit: SearchHit? = nil
    }

    let rows: [Row]
    let results: [CustomerSearchResult]

    init(projectIDs: [String], editable: String?, catalog: OmniCatalog, documents: [String: [EntryKey]],
         items: [PlanItem], shelves: [Shelf], indexes: [UUID: LibraryIndex], query: String,
         sources filter: CustomerSources = .omni, projectFolderID: String? = nil,
         customer: String? = nil, directories: [CustomerDirectory] = [], workScope: PlanWorkScope = .init(),
         ocr: OCRIndex = .init(), allowUnlinked: Bool = true) throws {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, Layout.invalid, limit: Policy.maxQuery)
        guard projectIDs.count <= OmniCatalog.maxProjects, items.count <= PlanPolicy.maxItems,
              editable.map({ projectIDs == [$0] }) ?? true else { throw PlanArchivePolicy.stale }
        try catalog.validate(items: items)
        try CustomerWorkbenchDocuments.validate(documents: documents, shelves: shelves, indexes: indexes)
        let work = try workScope.resolve(catalog: catalog)
        guard !work.unavailable, projectIDs.allSatisfy({ work.allowsProject($0) }) else { throw PlanWorkScope.outside }
        let folders = try OmniFolderIndex(catalog: catalog, work: work)
        if let customer {
            guard editable == nil, projectFolderID == nil, try folders.projectIDs(in: customer) == Set(projectIDs)
            else { throw OmniFolderIndex.unavailable }
            if !directories.isEmpty { try CustomerDirectory.validate([customer: directories]) }
        } else if !directories.isEmpty { throw MaterialPolicy.invalid }
        // The project sheet can search unlinked documents. Require its
        // original folder to still contain this exact project after a refresh.
        if projectFolderID != nil || (editable != nil && filter == .all) {
            guard let projectFolderID, let editable,
                  try folders.projectIDs(in: projectFolderID)?.contains(editable) == true
            else { throw PlanArchivePolicy.stale }
        }
        let scope = Set(projectIDs)
        let projects = catalog.projects.filter { scope.contains($0.id) }
        guard scope.count == projectIDs.count, projects.count == scope.count else { throw PlanArchivePolicy.stale }
        let term = query.clean
        let includeUnlinked = allowUnlinked && customer == nil && editable != nil && !term.isEmpty
        let searching = !term.isEmpty && !includeUnlinked
        var matches = [CustomerSearchResult]()
        var lookup = OCRLookup(ocr)
        var sources = [EntryKey: Source](), order = [EntryKey]()
        for project in projects {
            try Task.checkCancellation()
            if searching, let excerpt = MaterialExcerpt.find(term, in: project.name) {
                matches.append(.init(id: .project(project.id), title: project.name, field: Layout.project, excerpt: excerpt))
            }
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
            guard let id = item.project?.id, scope.contains(id) else { continue }
            try item.validate()
            guard identities.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            if searching, let match = CustomerSearchResult.task(item, term: term) { matches.append(match) }
            for key in item.documentKeys {
                if sources[key] == nil { order.append(key) }
                var source = sources[key] ?? Source()
                source.task = source.task ?? item.title
                source.tasks += 1
                if filter == .all { source.origins.insert(item.origin) }
                sources[key] = source
            }
        }

        var results = [Row](), seen = Set<EntryKey>()
        for shelf in shelves where includeUnlinked || !sources.isEmpty || !directories.isEmpty {
            let library = shelf.displayName
            let included = try CustomerDirectory.included(directories, in: shelf)
            let libraryMatch = !term.isEmpty && library.localizedCaseInsensitiveContains(term)
            for document in shelf.library.documents {
                try Task.checkCancellation()
                if !includeUnlinked && included.isEmpty && sources.isEmpty { break }
                let key = EntryKey(library: shelf.id, document: document.id)
                let linked = sources.removeValue(forKey: key)
                let shared = document.folderID.map(included.contains) == true
                guard linked != nil || shared || includeUnlinked, seen.insert(key).inserted else { continue }
                var source = linked ?? Source()
                source.shared = shared
                var hit: SearchHit?
                if includeUnlinked {
                    guard libraryMatch || document.title.localizedCaseInsensitiveContains(term) ||
                        document.tags.contains(where: { $0.localizedCaseInsensitiveContains(term) }) else { continue }
                } else if searching {
                    hit = AdvancedQuery.Evaluator.material(term, document, lookup: &lookup)
                    if hit == nil && libraryMatch {
                        hit = SearchHit(score: .zero, term: "", sourceID: nil, snippet: library, location: "知识库")
                    }
                    guard hit != nil else { continue }
                }
                let path = indexes[shelf.id]?.compactPath(to: document.folderID) ?? ""
                let location = path.isEmpty ? library : library + QuickOpenPolicy.breadcrumb + path
                results.append(Row(id: key, title: document.title, location: location,
                                   source: source, available: true, hit: hit))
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
        self.results = matches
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
    var customer: String? = nil
    let edit: (PlanItem) -> Void
    let selectProject: (String) -> Void

    private struct Request: Equatable, Sendable {
        let projects: [String]
        let editable: String?
        let sources: CustomerSources
        let projectFolderID: String?
        let customer: String?
        let manual: Bool
        let recognition: UUID
        let version: UUID
        let revisions: [CustomerWorkbenchDocuments.Revision]
        let query: String
    }

    @UIState private var query = ""
    @UIState private var manual = false
    @UIState private var pickingDirectories = false
    @UIState private var hits = [CustomerSearchResult]()
    @UIState private var rendered: Request?
    @UIState private var rows = [Row]()
    @UIState private var issue: String?
    @UIState private var error: String?
    @UIState private var limit = Layout.pageSize
    @UIState private var hovered: EntryKey?

    private var request: Request {
        Request(projects: projectIDs, editable: editableProject, sources: sources, projectFolderID: projectFolderID,
                customer: customer, manual: manual && editableProject != nil, recognition: model.recognition.generation,
                version: store.generation,
                revisions: model.shelves.map(CustomerWorkbenchDocuments.Revision.init), query: query)
    }

    var body: some View {
        let input = request
        VStack(spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.interval) {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: Layout.magnifier).foregroundStyle(Ink.secondary)
                    TextField(input.manual ? Layout.search : Layout.filter, text: $query)
                        .textFieldStyle(.plain)
                    if !query.isEmpty { IconButton(Layout.clearIcon, Layout.clear) { query = "" } }
                }
                .padding(.leading, MistLayout.interval).frame(height: PlannerLayout.stripHeight)
                .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                if let customer {
                    directoryButton(customer)
                } else if editableProject != nil {
                    Button(input.manual ? CustomerMaterialUI.scoped : CustomerMaterialUI.add) {
                        query = ""
                        manual.toggle()
                    }.fixedSize()
                }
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
                } else if rows.isEmpty && hits.isEmpty {
                    let empty = query.clean.isEmpty
                    BlankState(symbol: Layout.symbol, title: empty ? Layout.noLinks : Layout.noResults,
                               detail: empty ? (editableProject == nil ? Layout.help : Layout.bindHelp) : Layout.retry)
                } else {
                    ScrollView {
                        LazyVStack(spacing: MistLayout.compact) {
                            ForEach(hits.prefix(limit)) { hit in result(hit, input: input) }
                            ForEach(rows.prefix(limit)) { row in line(row, input: input) }
                            if max(rows.count, hits.count) > limit { Button(Layout.more) { limit += Layout.pageSize } }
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

    private func directoryButton(_ id: String) -> some View {
        let values = store.directories[id] ?? []
        let unavailable = values.contains { value in
            !model.shelves.contains { $0.id == value.library && $0.library.folders.contains { $0.id == value.folder } }
        }
        let label = unavailable ? CustomerMaterialUI.unavailable : CustomerMaterialUI.title
        return Button("\(label) · \(values.count)", systemImage: unavailable ? Layout.warning : "folder.badge.plus") {
            pickingDirectories = true
        }.fixedSize()
        .popover(isPresented: $pickingDirectories) {
            CustomerDirectoryPicker(model: model, store: store, customer: id) { pickingDirectories = false }
        }
    }

    private func result(_ hit: CustomerSearchResult, input: Request) -> some View {
        Button {
            do {
                guard model.omniEnabled, model.canSwitchEditor, input == request, rendered == input else { throw PlanArchivePolicy.stale }
                try store.checkRevision(input.version)
                switch hit.id {
                case .project(let id): selectProject(id)
                case .task(let id):
                    guard let item = store.items.first(where: { $0.id == id }), !item.missing,
                          input.sources.includes(item.origin), let project = item.project,
                          input.projects.contains(project.id) else { throw PlanArchivePolicy.stale }
                    edit(item)
                }
            } catch { self.error = error.localizedDescription }
        } label: {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: hit.title).lineLimit(1)
                CustomerHighlight(field: hit.field, excerpt: hit.excerpt)
            }
            .padding(.horizontal, MistLayout.interval)
            .frame(maxWidth: .infinity, minHeight: Layout.height, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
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
                        if let hit = row.hit, let excerpt = MaterialExcerpt.find(input.query, in: hit.snippet) {
                            CustomerHighlight(field: hit.location, excerpt: excerpt)
                        }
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
        .padding(.horizontal, MistLayout.interval).frame(minHeight: row.hit == nil ? Layout.height : CustomerMaterialUI.hitHeight)
        .background(hovered == row.id ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .onHover { inside in hovered = inside ? row.id : nil }
    }

    private func load(_ input: Request) async {
        hits = []
        guard let catalog = store.catalog else {
            issue = PlanArchivePolicy.stale.message
            rows = []
            rendered = input
            return
        }
        let items = store.items, documents = store.projectDocuments, shelves = model.shelves, indexes = model.indexes
        let ocr = model.recognition.index, workScope = store.preferences.workScope
        let directories = input.customer.flatMap { store.directories[$0] } ?? []
        let work = Task.detached(priority: .userInitiated) {
            if !input.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            return try OmniProjectDocumentPage(projectIDs: input.projects, editable: input.editable, catalog: catalog,
                                               documents: documents, items: items, shelves: shelves, indexes: indexes,
                                               query: input.query, sources: input.sources, projectFolderID: input.projectFolderID,
                                               customer: input.customer, directories: directories, workScope: workScope,
                                               ocr: ocr, allowUnlinked: input.manual)
        }
        do {
            let page = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, request == input else { return }
            rows = page.rows
            hits = page.results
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
