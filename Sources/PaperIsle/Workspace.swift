import SwiftUI
import Combine
import IsleCore
import UniformTypeIdentifiers
import OSLog

enum Panel: Identifiable {
    case drafts(EntryKey?)
    case tags(Shelf)
    case quickOpen
    case checklist(EntryKey?)
    case planner(PlanItem?, startToday: Bool = false)
    case board(Shelf, UUID?)
    case settings, advancedSearch, saveSearch
    case mcp
    case recovery
    case backup(Shelf?)
    case recognition(OCRScope)
    case capture(Clipping)
    case clippings(EntryKey?)
    case taskLinks(Entry, Clipping?)
    case source(Entry, Source, String)
    case export(Library, selected: UUID? = nil)
    case selection(Library, Set<UUID>, String?)
    case branch(Library, LibraryFolder)
    case organize(Library, OrganizationAction)
    case importPreview([URL])
    case openFolder(URL)
    case summary(Entry)
    case topic(TopicSelection)
    case create
    case folderInfo(Library, LibraryFolder)
    case placeIcon(PlaceIconTarget)
    case trashFolder(Library, LibraryFolder)
    case jump
    case smart(SmartRule)
    case shortcut(Entry)
    case relations(Entry)
    case subscription(Shelf)
    case subscriptions, publications
    case publication(Shelf, UUID?)
    case history(Entry)
    case folderSync(Library, UUID?)
    case usage(Library)
    case templates(Entry?)
    case health(Shelf)
    case duplicates(Shelf)
    case audit(Shelf)
    case auditFolder(URL, UUID?)
    var id: String {
        switch self {
        case .drafts: return "drafts"
        case .tags: return "tags"
        case .quickOpen: return "quickOpen"
        case .checklist: return "checklist"
        case .planner: return "planner"
        case .board: return "board"
        case .advancedSearch: return "advancedSearch"
        case .saveSearch: return "saveSearch"
        case .settings: return "settings"
        case .mcp: return "mcp"
        case .recovery: return "recovery"
        case .backup: return "backup"
        case .recognition: return "recognition"
        case .capture: return "capture"
        case .clippings: return "clippings"
        case .taskLinks: return "taskLinks"
        case .source: return "source"
        case .export: return "export"
        case .selection: return "selection"
        case .branch: return "branch"
        case .organize: return "organize"
        case .importPreview: return "importPreview"
        case .openFolder: return FolderOpeningUI.panel
        case .summary: return "summary"
        case .topic: return TopicUI.panelID
        case .create: return "create"
        case .folderInfo: return "folderInfo"
        case .placeIcon: return PlaceIconUI.panelID
        case .trashFolder: return "trashFolder"
        case .jump: return "jump"
        case .smart: return "smart"
        case .shortcut: return "shortcut"
        case .relations: return "relations"
        case .subscription: return "subscription"
        case .subscriptions: return "subscriptions"
        case .publications: return "publications"
        case .publication: return "publication"
        case .history: return "history"
        case .folderSync: return "folderSync"
        case .usage: return "usage"
        case .templates: return "templates"
        case .health: return "health"
        case .duplicates: return "duplicates"
        case .audit, .auditFolder: return "audit"
        }
    }
}

private struct Boot {
    var state = LocalState()
    var shelves = [Shelf]()
    var issues = [String]()
    var corrupt = false
    var updates = [UUID: Int]()
    var addedBaselines = false
    var publications: PublicationStore?
    var drafts: DraftStore?

    static func load() throws -> Self {
        var result = Boot()
        let fs = FileManager.default
        try fs.createDirectory(at: Desktop.home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do { result.drafts = try DraftStore.load() }
        catch { result.issues.append(error.localizedDescription) }
        do { result.publications = try PublicationStore.load() }
        catch { result.issues.append(error.localizedDescription) }
        do { result.state = try LocalState.read() } catch {
            result.corrupt = true
            result.issues.append("本机设置无法读取，原文件已保留。")
        }
        do {
            let library = fs.fileExists(atPath: Desktop.myLibrary.path)
                ? try LibraryStore.load(at: Desktop.myLibrary)
                : try LibraryStore.create(at: Desktop.myLibrary, name: Desktop.myName, hierarchical: true)
            result.shelves.append(.init(library: library, mode: .local))
        } catch { result.issues.append("\(Desktop.myName) · \(error.localizedDescription)") }
        for mount in result.state.mounts {
            do {
                let library = try LibraryStore.load(at: mount.url)
                guard library.id == mount.id, !result.shelves.contains(where: { $0.id == mount.id })
                else { throw Problem("文件夹与原挂载的知识库不一致。") }
                result.shelves.append(.init(library: library, mode: mount.mode))
                if mount.mode == .readOnly {
                    if let baseline = result.state.baselines?.first(where: { $0.libraryID == library.id }) {
                        result.updates[library.id] = baseline.changeCount(in: library)
                    } else {
                        let prior = result.state.baselines ?? []
                        result.state.baselines = prior + [LibraryBaseline(library)]
                        result.addedBaselines = true
                    }
                }
            } catch { result.issues.append("\(mount.url.lastPathComponent) · \(error.localizedDescription)") }
        }
        if result.state.examples, let example = Bundle.main.resourceURL?.appending(path: Desktop.sampleFolder),
           fs.fileExists(atPath: example.path) {
            do {
                let library = try LibraryStore.load(at: example)
                if !result.shelves.contains(where: { $0.id == library.id }) {
                    result.shelves.append(.init(library: library, mode: .example))
                }
            } catch { result.issues.append("示例 · \(error.localizedDescription)") }
        }
        return result
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published private(set) var shelves: [Shelf] = [] {
        didSet {
            pruneReadOnlyTabs()
            indexes = indexes.filter { id, _ in shelves.contains { $0.id == id } }
            for shelf in shelves where reloading || indexes[shelf.id]?.matches(shelf.library) != true {
                indexes[shelf.id] = LibraryIndex(shelf.library)
            }
            folderExpansion.prune(shelves: shelves, indexes: indexes)
            for tab in editorTabs where tab.existing && !tab.isReadOnly && !tab.closing {
                tab.checkSource(in: shelves.first(where: { $0.mode.writable && $0.id == tab.key.library })?.library)
            }
            reconcileReference()
            refreshIndex()
            recognition.synchronize(shelves, reload: reloading)
        }
    }
    private(set) var indexes = [UUID: LibraryIndex]()
    @Published var folderExpansion = FolderExpansionState()
    let folderScrollMemory = FolderScrollMemory()
    private var reloading = false
    private(set) lazy var recognition = OCRService(changed: { [weak self] in
        guard let self else { return }
        self.objectWillChange.send()
        // Changing the local text layer does not modify the library revision.
        // Refresh any active keyword search without losing a pending Return key.
        if self.query.clean.isEmpty {
            guard case .smart = self.scope else { return }
        }
        let submit = self.openFirstWhenReady
        self.search(prefer: self.current)
        self.openFirstWhenReady = submit
    })
    var activeReader: Entry? {
        if let editor = activeEditor { return editor.reading?.resolve(in: shelves) }
        return browsing ? nil : selected
    }

    var recognitionScope: OCRScope {
        if let tab = activeEditor {
            if tab.isReadOnly || (tab.existing && tab.original.sources.contains(where: \.supportsRecognition)) {
                return .document(tab.key)
            }
            return .place(tab.key.library, tab.input.folderID)
        }
        if !browsing, let selected, selected.doc.sources.contains(where: \.supportsRecognition) {
            return .document(selected.id)
        }
        return .place(scope.libraryID, scope.folderID)
    }
    private let database = LibraryDatabase(url: Desktop.database)
    private var indexing: Task<Void, Never>?
    @Published private(set) var indexStatus: IndexStatus = .working
    @Published private(set) var publications: PublicationStore?
    private var publicationPreview: UUID?
    @Published private(set) var drafts: DraftStore?
    @Published var browseTrail = BrowseTrail()
    @Published var reference: ReferenceTarget?
    let referenceFocus = ReferenceFocus()
    let referenceHistory = ReadingHistory(transient: true)
    @Published var tabState = EditorTabState() {
        didSet {
            if reference != nil { reconcileReference(previous: oldValue) }
            if let key = tabState.firstVisit(after: oldValue), containsDocument(key) {
                update { $0.recordVisit(key) }
            }
        }
    }
    @Published var recentlyClosed = ClosedEditors()
    @Published var closingEditor: EditorSession?
    @Published var leavingEditors = false
    private let draftWrites = DraftWriteQueue()
    private var changingDrafts: Bool { draftWrites.busy }
    @Published private(set) var subscriptionCounts = [UUID: Int]()
    @Published private(set) var browsing = false
    @Published var expanded = Set<Scope>()
    @Published var checked = Set<EntryKey>()
    @Published var filters = LibraryFilter() {
        didSet { if oldValue != filters { checked.removeAll(); search() } }
    }
    @Published private(set) var results: [Entry] = []
    private var folderResultScope: Scope?
    var folderArticles: [Entry] {
        guard showingHome, folderResultScope == scope, let first = results.first, let shelf = scopedShelf,
              first.library.id == shelf.id, first.library.root == shelf.library.root,
              first.library.revision == shelf.library.revision, first.mode == shelf.mode else { return [] }
        return results
    }
    @Published private(set) var local = LocalState()
    @Published private(set) var current: EntryKey?
    @Published private(set) var scope: Scope = .all
    @Published private(set) var surface = BrowserSurface.directory
    @Published private(set) var queryIssue: String?
    @Published private(set) var relevance = true
    @Published var recentLibraryID: UUID?
    private var openFirstWhenReady = false
    private var matches = [EntryKey: SearchHit]()
    func searchHit(for key: EntryKey) -> SearchHit? { matches[key] }

    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            checked.removeAll()
            relevance = true
            search(delay: true)
        }
    }
    let readingHistory = ReadingHistory()
    let clippings = ClippingStore()
    lazy var plans = PlanStore()
    var taskLinks: TaskLinkStore { plans.taskLinks }
    let omniWrites = OmniWriteback()
    lazy var omniRefresh = OmniRefreshController(checkpoint: .init(home: Desktop.home)) { [weak self] trigger in
        guard let self else { throw CancellationError() }
        return try await self.readOmni(trigger)
    }
    var plannerVisible = false { didSet { updateOmniRefresh() } }
    var editingPlan = false { didSet { updateOmniRefresh() } }
    lazy var taskTransfer = TaskTransfer(store: taskLinks, destination: OmniFocusBridge(),
                                        catalog: { [weak self] in self?.plans.catalog }) { [weak self] in
        self?.omniEnabled == true
    }
    let captureSelection = PassthroughSubject<Void, Never>()
    @Published var clippingTarget: ClippingTarget?
    var editingTemplate = false
    @Published var writingClipping = false
    let readingActions = PassthroughSubject<ReadingAction, Never>()
    @Published private(set) var focus = false
    func preferFocus(_ enabled: Bool) {
        if !browsing, selected != nil { focus = enabled }
        if local.lastFocus != enabled { update { $0.lastFocus = enabled } }
    }
    @Published var panel: Panel? { didSet { updateOmniRefresh() } }
    @Published var removal: Entry?
    @Published var errorMessage: String?
    @Published var inProgress = false { didSet { updateOmniRefresh() } }
    @Published var busySearching = false
    @Published var started = false
    @Published var status: String?
    @Published var requestSearch: UUID?
    private var pending: ReadingDestination?
    private var invalidSettings = false
    private var finder: Task<Void, Never>?
    private var clearMessage: Task<Void, Never>?

    var selected: Entry? { results.first { $0.id == current } }
    var serif: Bool {
        get { focus ? local.focusSerif ?? (appearance.style == .mist) : local.serif }
        set {
            update { value in
                if focus { value.focusSerif = newValue } else { value.serif = newValue }
            }
        }
    }
    var scopeTitle: String {
        switch scope {
        case .all: return "全部文档"
        case .saved: return "我的收藏"
        case .smart(let id): return local.rules?.first { $0.id == id }?.name ?? "智能文件夹"
        case .library(let id): return shelves.first { $0.id == id }?.displayName ?? "知识库"
        case let .folder(id, folder): return indexes[id]?.byID[folder]?.name ?? "文件夹"
        }
    }
    var active: Shelf? {
        if let id = scope.libraryID { return shelves.first { $0.id == id } }
        return shelves.first { $0.id == current?.library }
    }
    var writable: [Shelf] { shelves.filter(\.mode.writable) }

    private var openingWindow = false

    func launch() {
        // In background mode the app outlives its last window. Reload the
        // libraries before reusing its checkpoint, including current grants.
        guard !started || (!inProgress && editorTabs.isEmpty && local.writingTabs?.enabled == true) else { return }
        started = true
        openingWindow = true
        refresh()
    }

    func refresh() {
        guard !inProgress, !leavingEditors, draftWrites.reserve() else { return }
        inProgress = true
        Task {
            defer { inProgress = false; draftWrites.release() }
            do {
                let boot = try await Task.detached(priority: .userInitiated) { try Boot.load() }.value
                let firstLoad = shelves.isEmpty
                reloading = true
                shelves = boot.shelves
                reloading = false
                local = boot.state
                publicationPreview = nil
                publications = boot.publications
                drafts = boot.drafts
                invalidSettings = boot.corrupt
                subscriptionCounts = boot.updates
                if boot.addedBaselines && !invalidSettings { update { _ in } }
                if firstLoad {
                    if let restored = local.openFolders {
                        expanded = restored
                    } else if let example = shelves.first(where: { $0.mode == .example }) {
                        expanded.insert(.library(example.id))
                    }
                    focus = local.prefersFocus
                    if let restored = local.lastBrowse {
                        scope = restored
                        surface = local.restoredSurface
                        browsing = true
                        focus = false
                    } else if local.last == nil {
                        browsing = true
                        focus = false
                    } else if let last = local.last,
                              let doc = shelves.first(where: { $0.id == last.library })?.library.documents.first(where: { $0.id == last.document }),
                              let folder = doc.folderID {
                        scope = .folder(last.library, folder)
                    }
                }
                if !boot.issues.isEmpty { errorMessage = boot.issues.joined(separator: "\n") }
                // An active filter must never widen to a parent or every library during a refresh.
                if !hasConditions {
                    if case .smart(let id) = scope, local.rules?.contains(where: { $0.id == id }) != true { scope = .all }
                    if let id = scope.libraryID {
                        if indexes[id] == nil { scope = .all }
                        else if let folder = scope.folderID, indexes[id]?.byID[folder] == nil { scope = .library(id) }
                    }
                }
                if !surface.accepts(scope) { surface = .directory }
                if let recentLibraryID, indexes[recentLibraryID] == nil { self.recentLibraryID = nil }
                expandPath()
                checked.removeAll()
                if openingWindow {
                    openingWindow = false
                    restoreEditorTabs()
                }
                if let target = pending {
                    pending = nil
                    follow(target)
                } else { search(prefer: current ?? local.last) }
                Desktop.log.info("Loaded \(boot.shelves.count, privacy: .public) libraries")
            } catch { report(error) }
        }
    }

    func report(_ error: Error) {
        Desktop.log.error("Desktop action failed: \(String(describing: type(of: error)), privacy: .public)")
        errorMessage = error.localizedDescription
    }

    func notify(_ message: String) {
        clearMessage?.cancel()
        status = message
        clearMessage = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { status = nil }
        }
    }

    func restoreBrowser(_ page: BrowsePage) {
        guard page.valid(shelves: shelves, indexes: indexes, rules: local.rules ?? []) else { return }
        if activeEditorID != nil { tabState.select(nil) }
        if trailStop == .page(page) { return }
        checked.removeAll()
        scope = page.scope
        surface = page.surface
        recentLibraryID = page.recent
        browsing = page.reader == nil
        focus = page.focus
        filters = page.filters
        query = page.query
        current = page.reader
        expandPath()
        search(prefer: page.reader, restoring: page)
    }

    func setScope(_ newValue: Scope, surface next: BrowserSurface = .directory) {
        if activeEditorID != nil { tabState.select(nil) }
        surface = next.accepts(newValue) ? next : .directory
        checked.removeAll()
        focus = false
        browsing = true
        scope = newValue
        filters = LibraryFilter()
        expandPath()
        query = ""
        current = nil
        search()
    }

    // Return may arrive during the debounce window. Only this request may auto-open.
    @discardableResult func submitSearch() -> Bool {
        guard panel == nil, !query.clean.isEmpty, queryIssue == nil else { return false }
        if busySearching { openFirstWhenReady = true; return true }
        guard let key = results.first?.id else { return false }
        choose(key)
        return true
    }

    var readingDestination: EntryKey? {
        guard browsing else { return current }
        if showingRecent || showingOverview {
            let id = showingRecent ? recentLibraryID : scope.libraryID
            if let visit = recentVisits.first(where: { (id == nil || $0.key.library == id) && containsDocument($0.key) }) {
                return visit.key
            }
            if showingRecent { return nil }
        }
        return current
    }

    func choose(_ key: EntryKey) {
        guard !busySearching, results.contains(where: { $0.id == key }) else { return }
        if !browsing, key == current, matches[key]?.term.isEmpty == false {
            readingActions.send(.searchResult)
            return
        }
        selectForReading(key)
    }

    private func selectForReading(_ key: EntryKey) {
        let opened = browsing || current != key
        if browsing { focus = local.prefersFocus }
        browsing = false
        checked.removeAll()
        current = key
        guard opened else { return }
        update {
            $0.last = key
            $0.recordVisit(key)
        }
    }

    func openRecent(_ key: EntryKey) {
        guard containsDocument(key) else { notify("文档暂不可用"); return }
        let contained = showingHome && scopedShelf?.library.documents.contains(where: {
            $0.id == key.document && $0.folderID == currentFolderID
        }) == true
        guard ((contained || showingOverview) && scope.libraryID == key.library) || showingRecent else { navigate(key); return }
        let loading = busySearching || !results.contains { $0.id == key }
        selectForReading(key)
        if loading { search(prefer: key) }
    }

    func finishReading() {
        readingHistory.flush()
        guard !invalidSettings else { return }
        update {
            $0.rememberBrowse(browsing ? scope : nil, surface: surface)
            $0.openFolders = expanded
            if !browsing, let current { $0.last = current }
        }
    }

    func chooseOffset(_ distance: Int) {
        guard let index = results.firstIndex(where: { $0.id == current }),
              results.indices.contains(index + distance) else { return }
        choose(results[index + distance].id)
    }

    func toggleStar(_ key: EntryKey) {
        update { state in
            if state.favorites.contains(key) { state.favorites.remove(key) } else { state.favorites.insert(key) }
        }
        if scope == .saved { search() }
    }

    func update(_ change: (inout LocalState) -> Void) {
        var next = local
        change(&next)
        do { try persist(next) } catch { report(error) }
    }

    private func persist(_ state: LocalState) throws {
        guard !invalidSettings else { throw Problem("本机设置损坏，已暂停更新设置以保护原文件。") }
        try state.save()
        local = state
    }

    private func refreshIndex() {
        let data = shelves
        indexing?.cancel()
        indexStatus = .working
        indexing = Task { [database] in
            do {
                try Task.checkCancellation()
                try await database.sync(data)
                if !Task.isCancelled { indexStatus = .ready }
            } catch {
                guard !Task.isCancelled else { return }
                Desktop.log.error("Index synchronization failed, using in-memory search")
                indexStatus = .fallback
            }
        }
    }

    func reloadFolderOrder(in scope: Scope) {
        if showingHome && self.scope == scope { search() }
    }

    private func search(prefer: EntryKey? = nil, delay: Bool = false, afterInlineEdit: Bool = false,
                        restoring page: BrowsePage? = nil) {
        finder?.cancel()
        openFirstWhenReady = false
        let data = shelves, scope = scope, raw = query, key = prefer ?? current
        let request = FolderBrowseRequest(surface: surface, scope: scope, query: raw, filter: filters, state: local)
        let state = request.state, filter = request.filter
        let ranked = relevance
        queryIssue = nil
        busySearching = true
        finder = Task {
            if delay { try? await Task.sleep(nanoseconds: Desktop.queryDelay) }
            guard !Task.isCancelled else { return }
            let parsed: AdvancedQuery
            do {
                if !raw.isEmpty || filter != LibraryFilter() { try validateSearchScope(scope) }
                parsed = try AdvancedQuery(raw)
            } catch {
                matches = [:]
                folderResultScope = nil
                results = []
                current = nil
                checked.removeAll()
                focus = false
                browsing = true
                queryIssue = error.localizedDescription
                busySearching = false
                Desktop.log.info("Rejected invalid search conditions")
                return
            }
            // Do not consume Return on a provisional native-only result while
            // the local recognition cache is still loading or being cleared.
            if recognition.loading, let worker = recognition.worker {
                if !parsed.isEmpty { await worker.value }
                else if case .smart = scope { await worker.value }
                guard !Task.isCancelled else { return }
            }
            let recognized = recognition.index
            let task = Task.detached(priority: .userInitiated) { [database] in
                var candidates: Set<EntryKey>?
                var status: IndexStatus?
                if let term = parsed.indexTerm {
                    do {
                        candidates = try await database.matching(term, in: data)
                        status = .ready
                    } catch {
                        status = .fallback
                        if !Task.isCancelled { Desktop.log.error("Falling back to in-memory search") }
                    }
                }
                let result = Catalogue.evaluate(shelves: data, state: state, scope: scope, query: parsed,
                                                filter: filter, candidates: candidates, relevance: ranked, recognized: recognized)
                return (result, status)
            }
            let (result, status) = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            if let status { indexStatus = status }
            matches = result.matches
            let hits = result.entries
            if !parsed.isEmpty { Desktop.log.info("Completed search, results: \(hits.count, privacy: .public)") }
            if request.layered {
                Desktop.log.info("Loaded immediate folder level, articles: \(hits.count, privacy: .public)")
            }
            folderResultScope = request.layered ? scope : nil
            results = hits
            checked.formIntersection(hits.map(\.id))
            let retained = hits.contains(where: { $0.id == key })
            let lostReader = !retained && key != nil && !browsing && current == key
            if lostReader && (afterInlineEdit || page?.reader != nil) {
                // A historical match may now be gone, even though the document
                // still exists. Never open a different hit as its replacement.
                browsing = true
                focus = false
            }
            current = retained ? key : hits.first?.id
            if current == nil { focus = false }
            busySearching = false
            if lostReader, let page, let fallback = trailStop {
                browseTrail.recover(page, with: fallback)
            }
            if openFirstWhenReady {
                openFirstWhenReady = false
                if panel == nil, browsing, let first = hits.first { choose(first.id) }
            }
        }
    }

    func openURL(_ url: URL) {
        guard let target = ReadingDestination(url) else { errorMessage = "纸屿链接格式无效。"; return }
        guard panel == nil else { errorMessage = "请先结束当前操作，再打开回链。"; return }
        if !started || (inProgress && shelves.isEmpty) { pending = target; launch(); return }
        guard !inProgress else { errorMessage = "知识库正忙，请稍后再打开链接。"; return }
        follow(target)
    }

    func navigate(_ key: EntryKey, recordVisit: Bool = true) {
        if activeEditorID != nil { tabState.select(nil) }
        guard let doc = shelves.first(where: { $0.id == key.library })?.library.documents.first(where: { $0.id == key.document })
        else { errorMessage = "回链文档暂不可用，请检查相关知识库是否已挂载。"; search(); return }
        if recordVisit { selectForReading(key) }
        else if browsing { focus = local.prefersFocus }
        surface = .directory
        scope = .place(key.library, doc.folderID)
        browsing = false
        filters = LibraryFilter()
        expandPath()
        query = ""
        search(prefer: key)
    }

    func newDocument(files: [URL] = []) {
        guard !inProgress, panel == nil else { return }
        guard let destination = commandDestination.creation else { rejectInvalidDestination(); return }
        newDocument(at: destination, files: files)
    }

    func newDocument(at destination: CommandDestination.Creation, files: [URL]) {
        guard !inProgress, panel == nil, destination.shelf.mode.writable else { return }
        guard files.count <= Policy.maxFiles else { errorMessage = "一次最多导入 \(Policy.maxFiles) 个文件。"; return }
        guard files.allSatisfy({ $0.isFileURL && !$0.hasDirectoryPath && Policy.extensions.contains($0.pathExtension.lowercased()) })
        else { errorMessage = AttachmentFormat.supported; return }
        let title = files.first?.deletingPathExtension().lastPathComponent ?? ""
        let document = Document(title: String(title.prefix(Policy.maxName)), body: "",
                                folderID: destination.folderID, tags: destination.tags)
        openEditor(destination.shelf.library, document, files)
    }

    func edit(_ entry: Entry, opening: TabOpening = .foreground) {
        guard entry.mode.writable else { errorMessage = "该知识库以只读方式打开。"; return }
        if let tab = editor(for: entry.id) {
            if opening == .foreground { openEditorTab(tab) }
        } else if opening == .background && (drafts == nil || changingDrafts) {
            notify(FolderBrowsePolicy.checkDrafts)
        } else if drafts?.items.contains(where: { $0.existing && $0.documentID == entry.doc.id && $0.libraryID == entry.library.id }) == true {
            if opening == .foreground { panel = .drafts(entry.id) }
            else { notify(FolderBrowsePolicy.chooseDraft) }
        } else {
            openEditor(entry.library, entry.doc, [], opening: opening)
        }
    }

    func save(_ document: Document, in library: Library, files: [URL], removing removedIDs: Set<UUID> = [],
              images: [NoteImage] = [], finishing draft: DraftRecord? = nil, editor: EditorSession? = nil) async throws {
        if let draft, draft.documentID != document.id { throw DraftPolicy.stale }
        let key = EntryKey(library: library.id, document: document.id)
        if let editor {
            guard !editor.isReadOnly, activeEditor === editor, editor.key == key else { throw WritingPolicy.stale }
        } else if self.editor(for: key) != nil { throw TabPolicy.inUse }
        let destination: CommitDestination = editor == nil ? .reader("文档已保存") : .stay
        try await commitDocument(document.id, in: library, destination: destination, finishing: draft,
                                 imageChange: .save(document, removing: removedIDs)) { policy in
            try DocumentHistory.save(document, in: library, importing: files, removing: removedIDs,
                                     images: images, imagePolicy: policy)
        }
    }

    func restoreHistory(_ record: DocumentHistory.Record, for entry: Entry) async throws {
        guard editor(for: entry.id) == nil else { throw TabPolicy.inUse }
        guard entry.mode.writable, record.key == entry.id else { throw Problem("文档只读或版本不匹配。") }
        try await commitDocument(entry.doc.id, in: entry.library, destination: .reader("历史版本已恢复，恢复前的内容已保留")) { _ in
            try DocumentHistory.restore(record, in: entry.library)
        }
    }

    func saveInline(_ document: Document, replacing entry: Entry) async throws {
        try await updateEntry(entry, operation: .inline) { shelf, drafts in
            try InlineEdit.save(document, replacing: entry, in: shelf, drafts: drafts)
        }
    }

    func saveLink(_ proposal: LinkProposal) async throws {
        try await updateEntry(proposal.source, operation: .wikiLink) { shelf, drafts in
            try proposal.save(in: shelf, drafts: drafts)
        }
    }

    private enum EntryOperation: String { case inline, wikiLink }

    private func updateEntry(_ entry: Entry, operation: EntryOperation,
                             write: @escaping @Sendable (Shelf, DraftStore) throws -> Library) async throws {
        guard !inProgress, !changingDrafts, editor(for: entry.id) == nil else { throw InlineEdit.busy }
        guard let drafts else { throw DraftPolicy.unavailable }
        guard let shelf = shelves.first(where: { $0.id == entry.id.library }) else { throw InlineEdit.stale }
        let trace = operation.rawValue + "/" + UUID().uuidString
        Desktop.log.info("Inline edit started \(trace, privacy: .public)")
        do {
            try await commitDocument(entry.doc.id, in: shelf.library, destination: .stay) { _ in
                try write(shelf, drafts)
            }
            Desktop.log.info("Inline edit committed \(trace, privacy: .public)")
        } catch {
            Desktop.log.error("Inline edit rejected \(trace, privacy: .public)")
            throw error
        }
    }

    private enum CommitDestination {
        case reader(String)
        case stay
    }

    private func commitDocument(_ documentID: UUID, in library: Library, destination: CommitDestination,
                                finishing draft: DraftRecord? = nil, imageChange: LibraryLayoutPrompt.Change? = nil,
                                _ write: @escaping @Sendable (ImageMovePolicy) throws -> Library) async throws {
        guard !inProgress, writable.contains(where: { $0.id == library.id && $0.library.root == library.root &&
                $0.library.revision == library.revision }) else {
            throw Problem("知识库已变化或为只读，无法保存。")
        }
        inProgress = true
        defer { inProgress = false }
        // Ask before creating a history snapshot or touching the recovery draft.
        let policy = try await imageChange?.decision(in: library) ?? .move
        let value = try await Task.detached(priority: .userInitiated) { try write(policy) }.value
        // Publishing a revision starts authorization previews that briefly
        // share the same directory lock as the draft archive.
        if let draft {
            do { try await replaceDraft(draft, with: nil) }
            catch {
                DraftPolicy.log.error("Saved document retained its previous draft")
                errorMessage = "文档已保存。草稿清理失败，已保留原草稿。请刷新后核对。"
            }
        }
        guard let index = shelves.firstIndex(where: { $0.id == value.id }) else { throw Problem("知识库已移除。") }
        shelves[index].library = value
        // Inline edits leave the sheet, current filters and reading history intact.
        guard case let .reader(message) = destination else {
            search(prefer: current, afterInlineEdit: true)
            return
        }
        let key = EntryKey(library: value.id, document: documentID)
        update { $0.last = key }
        panel = nil
        navigate(key, recordVisit: false)
        notify(message)
    }

    /// Library refresh, removal and termination already honor inProgress.
    /// Hold the same gate through the last complete per-original cache commit.
    func performRecognition(_ action: (OCRService) -> Void) {
        guard !inProgress, !recognition.busy, !changingDrafts, !writingActive else { return }
        action(recognition)
        guard let worker = recognition.worker else { return }
        inProgress = true
        Task {
            await worker.value
            inProgress = false
        }
    }

    func performBackup(_ plan: BackupPlan) async throws -> BackupResult {
        guard !inProgress, !changingDrafts, !writingActive else { throw InlineEdit.busy }
        let snapshot = shelves
        try plan.preview.source.check(snapshot)
        inProgress = true
        defer { inProgress = false }
        let task = Task.detached(priority: .userInitiated) { try plan.commit(shelves: snapshot) }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    func openRestored(_ library: Library) async throws {
        try await addLibrary(url: library.root, expecting: library)
    }

    func addLibrary(url: URL, create name: String? = nil, expecting restored: Library? = nil) async throws {
        guard !inProgress else { throw Problem("正在处理其他操作。") }
        guard restored == nil || (name == nil && restored?.root == url) else { throw BackupPlan.stale }
        if name != nil && local.mounts.count >= Desktop.maxMounts { throw Problem("挂载数量已达上限。") }
        inProgress = true
        defer { inProgress = false }
        let library = try await Task.detached(priority: .userInitiated) {
            if let name { return try LibraryStore.create(at: url, name: name, hierarchical: true) }
            if restored != nil { try BackupDestination.validateDirectory(url) }
            let value = try LibraryStore.load(at: url)
            if let restored {
                guard value.id == restored.id, value.revision == restored.revision, value.name == restored.name,
                      value.documents == restored.documents, value.folders == restored.folders else {
                    throw Problem("恢复出的知识库在打开前已经变化，未挂载。")
                }
            }
            return value
        }.value
        guard !shelves.contains(where: { $0.id == library.id || $0.library.root.resolvingSymlinksInPath() == library.root.resolvingSymlinksInPath() })
        else { throw Problem("此知识库或其副本已挂载。可先移除旧挂载，再打开新副本。") }
        let shelf = Shelf(library: library, mode: name == nil ? .readOnly : .editor)
        var state = local
        try state.register(shelf)
        try persist(state)
        shelves.append(shelf)
        setScope(.library(library.id), surface: .home)
        panel = nil
        notify(name == nil ? "已只读挂载" : "已创建知识库")
    }

    func remove(_ id: UUID) throws {
        guard !editorTabs.contains(where: { !$0.isReadOnly && $0.input.libraryID == id }) else { throw TabPolicy.inUse }
        guard !inProgress else { throw Problem("正在处理其他操作。") }
        guard local.mounts.contains(where: { $0.id == id }) else { throw MCPPermission.stale }
        var next = local
        next.mounts.removeAll { $0.id == id }
        next.removeDiscoveryItems { $0.library == id }
        next.baselines?.removeAll { $0.libraryID == id }
        next.forgetFolderViews(library: id)
        // Removing a mount cannot silently leave the detached library visible to AI clients.
        // If persisting settings fails, access stays revoked.
        try MCPAccess.revoke(id: id)
        try persist(next)
        subscriptionCounts[id] = nil
        shelves.removeAll { $0.id == id }
        setScope(.all)
    }

    func removeDocument(_ entry: Entry) async throws {
        guard editor(for: entry.id) == nil else { throw TabPolicy.inUse }
        guard !inProgress, entry.mode.writable,
              let index = shelves.firstIndex(where: { $0.id == entry.library.id && $0.mode.writable &&
                  $0.library.revision == entry.library.revision &&
                  $0.library.documents.contains(entry.doc) })
        else { throw Problem("知识库已变化、未连接、正忙或只读，未移除文档。") }
        inProgress = true
        defer { inProgress = false }
        let value = try await Task.detached(priority: .userInitiated) {
            try LibraryStore.remove(entry.doc, from: entry.library, backupAt: RecoveryCopy.makeDestination())
        }.value
        shelves[index].library = value
        readingHistory.forget(entry.id)
        update {
            $0.favorites.remove(entry.id)
            $0.removeDiscoveryItems { $0 == entry.id }
            if $0.last == entry.id { $0.last = nil }
        }
        search()
        notify("已移除，可在“文件”菜单中恢复")
    }

    func removeFolder(_ folder: LibraryFolder, from library: Library) async throws {
        let affected = library.descendantIDs(of: folder.id)
        guard !editorTabs.contains(where: { tab in
            tab.input.libraryID == library.id && (tab.input.folderID.map(affected.contains) == true ||
                (tab.existing && tab.original.folderID.map(affected.contains) == true))
        }) else { throw TabPolicy.inUse }
        guard !inProgress, let index = shelves.firstIndex(where: {
            $0.id == library.id && $0.mode.writable && $0.library.revision == library.revision
        }) else { throw Problem("知识库已变化或为只读。") }
        inProgress = true
        defer { inProgress = false }
        let updated = try await Task.detached(priority: .userInitiated) {
            try LibraryStore.removeFolder(folder.id, from: library, backupAt: RecoveryCopy.makeDestination())
        }.value
        shelves[index].library = updated
        let survivors = Set(updated.documents.map(\.id))
        update { $0.removeDiscoveryItems { $0.library == library.id && !survivors.contains($0.document) } }
        expanded = expanded.filter { scope in
            guard scope.libraryID == library.id, let id = scope.folderID else { return true }
            return indexes[library.id]?.byID[id] != nil
        }
        panel = nil
        setScope(.place(library.id, folder.parentID), surface: showingHome ? .home : .directory)
        notify("文件夹和其中的内容已移入本机回收站")
    }

    func restore(_ record: RecoveryCopy) async throws {
        guard !inProgress, let index = shelves.firstIndex(where: { $0.id == record.key.library && $0.mode.writable })
        else { throw Problem("请先连接原知识库并启用编辑。") }
        let original = shelves[index].library
        inProgress = true
        defer { inProgress = false }
        let value = try await Task.detached(priority: .userInitiated) {
            if record.info.isFolder {
                return try LibraryStore.restoreFolder(from: record.url, in: original, expectedID: record.info.itemID)
            }
            return try LibraryStore.restore(from: record.url, in: original)
        }.value
        shelves[index].library = value
        if record.info.isFolder {
            openFolder(.folder(original.id, record.info.itemID))
            notify("已恢复 \(record.info.folderCount) 个文件夹和 \(record.info.documentCount) 篇文档")
        } else {
            update { $0.last = record.key }
            navigate(record.key, recordVisit: false)
            notify("已恢复文档")
        }
    }

    func toggleWrite(_ mount: Mount) throws {
        guard !inProgress else { throw Problem("正在处理其他操作。") }
        if mount.mode == .readOnly, publications?.items.contains(where: { $0.id == mount.id && $0.path == mount.path }) == true {
            throw Problem("本机发布的共享库仅供查阅，请在原知识库中编辑后重新发布。")
        }
        guard let index = local.mounts.firstIndex(of: mount),
              let i = shelves.firstIndex(where: { $0.id == mount.id }) else { throw Problem("此知识库未连接。") }
        var next = local
        next.mounts[index].mode = mount.mode == .editor ? .readOnly : .editor
        next.baselines?.removeAll { $0.libraryID == mount.id }
        if next.mounts[index].mode == .readOnly {
            next.baselines = (next.baselines ?? []) + [LibraryBaseline(shelves[i].library)]
        }
        try persist(next)
        shelves[i].mode = next.mounts[index].mode
        subscriptionCounts[mount.id] = nil
        search()
    }

    func toggleExamples() {
        update { $0.examples.toggle() }
        refresh()
    }

    @discardableResult
    func markRead(_ shelf: Shelf, ids: Set<UUID>? = nil) -> Bool {
        guard !inProgress, shelf.mode == .readOnly, let live = shelves.first(where: { $0.id == shelf.id }),
              live.mode == .readOnly, live.library.root == shelf.library.root,
              live.library.revision == shelf.library.revision,
              let prior = local.baselines?.first(where: { $0.libraryID == shelf.id }),
              let unread = subscriptionCounts[shelf.id], unread > 0 else {
            errorMessage = "知识库已有变化，请重新查看更新。"
            return false
        }
        do {
            let baseline: LibraryBaseline
            let remaining: Int
            if let ids {
                guard !ids.isEmpty, ids.count <= unread else { throw Problem("所选更新已变化，请重新查看。") }
                baseline = try prior.acknowledging(ids, in: live.library)
                remaining = unread - ids.count
            } else {
                baseline = LibraryBaseline(live.library)
                remaining = 0
            }
            var next = local
            next.baselines = (next.baselines ?? []).filter { $0.libraryID != shelf.id } + [baseline]
            try persist(next)
            subscriptionCounts[shelf.id] = remaining > 0 ? remaining : nil
            Desktop.log.info("Acknowledged changes: \(unread - remaining, privacy: .public), remaining: \(remaining, privacy: .public)")
            return true
        } catch { report(error); return false }
    }

    func saveRule(_ rule: SmartRule) throws {
        try rule.validate()
        var next = local
        var rules = next.rules ?? []
        rules.removeAll { $0.id == rule.id }
        guard !rules.contains(where: { Organization.key($0.name) == Organization.key(rule.name) }) else {
            throw Problem("已有同名智能文件夹。")
        }
        next.rules = rules + [rule]
        try persist(next)
        panel = nil
        setScope(.smart(rule.id))
    }

    func openLibraryFolder(_ preview: LibraryOpening, action: FolderOpeningChoice.Action) async throws {
        guard canSwitchEditor, case .openFolder(let root) = panel, root == preview.library.root else {
            throw FolderOpeningUI.stale
        }
        let choice = try folderOpeningChoice(preview)
        let mode = try choice.access(for: action)
        inProgress = true
        defer { inProgress = false }
        let current = try await Task.detached(priority: .userInitiated) {
            try preview.confirmed(writable: action == .edit)
        }.value
        try Task.checkCancellation()
        guard case .openFolder(let active) = panel, active == root,
              try folderOpeningChoice(current) == choice else { throw FolderOpeningUI.stale }
        if action != .show {
            let shelf = Shelf(library: current.library, mode: mode)
            var next = local
            try next.register(shelf)
            try persist(next)
            shelves.append(shelf)
        }
        panel = nil
        setScope(.library(current.library.id), surface: .home)
        notify(FolderOpeningUI.success(mode))
        Desktop.log.info("Opened library folder, writable: \(mode.writable, privacy: .public)")
    }

    func mountExisting() {
        guard let url = FilePanels.directory("选择包含 paperisle.json 的纸屿知识库", action: "只读挂载") else { return }
        Task {
            do { try await addLibrary(url: url) } catch { report(error) }
        }
    }
}

@MainActor enum FilePanels {
    static func directory(_ message: String, action: String) -> URL? {
        let dialog = NSOpenPanel()
        dialog.canChooseFiles = false
        dialog.canChooseDirectories = true
        dialog.canCreateDirectories = true
        dialog.message = message
        dialog.prompt = action
        return dialog.runModal() == .OK ? dialog.url : nil
    }

    static func documents(oneTopic: Bool = true) -> [URL] {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = Policy.extensions.compactMap { UTType(filenameExtension: $0) }
        dialog.message = oneTopic ? "选择要添加到当前文档的资料。" : AttachmentFormat.supported + "多选时可分别导入或合并。"
        dialog.allowsMultipleSelection = true
        dialog.prompt = "添加资料"
        return dialog.runModal() == .OK ? dialog.urls : []
    }

    static func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

extension Workspace {
    var currentFolderID: UUID? { scope.folderID }
    var scopedShelf: Shelf? { shelves.first { $0.id == scope.libraryID } }
    var scopedIndex: LibraryIndex? { scope.libraryID.flatMap { indexes[$0] } }

    func expandPath() {
        guard let id = scope.libraryID, let index = indexes[id] else { return }
        var path = expanded
        path.insert(.library(id))
        path.formUnion(index.path(to: scope.folderID).map { Scope.folder(id, $0.id) })
        if path != expanded { expanded = path }
    }

    func showDirectory() {
        if activeEditorID != nil { tabState.select(nil) }
        focus = false
        browsing = true
        expandPath()
    }

    func saveSearch(named name: String) throws {
        let saved = SavedSearch(name: name.clean, scope: scope, query: query.clean, filter: filters)
        var next = local
        try next.saveSearch(saved)
        try persist(next)
        Desktop.log.info("Stored search, count: \(self.savedSearches.count, privacy: .public)")
        panel = nil
        notify("已保存到侧栏")
    }

    func orderByRelevance() {
        relevance = true
        search()
    }

    func orderBy(_ order: LibraryOrder) {
        relevance = false
        update { $0.order = order }
        search()
    }

    func chooseTag(_ tag: String) {
        focus = false
        browsing = true
        filters.tag = filters.tag == tag ? nil : tag
    }

    func startFolder() {
        guard panel == nil, !inProgress else { return }
        guard let target = commandFolderParent, target.mode.writable else { rejectInvalidDestination(); return }
        panel = .organize(target.library, .create(parentID: commandFolderID))
    }

    func shareFolder(_ library: Library, folderID: UUID) {
        guard panel == nil, !inProgress,
              let folder = library.folders.first(where: { $0.id == folderID }),
              shelves.contains(where: { $0.id == library.id && $0.library.revision == library.revision })
        else { notify("目录已变化或正在处理其他操作，请稍后重试"); return }
        panel = .branch(library, folder)
    }

    func shareResults() {
        guard !busySearching, !inProgress, panel == nil, let shelf = scopedShelf,
              !results.isEmpty, results.allSatisfy({ $0.library.id == shelf.id && $0.library.revision == shelf.library.revision })
        else { return }
        panel = .selection(shelf.library, Set(results.map(\.doc.id)), scopeTitle)
    }

    func upgradeLayout(in library: Library) async throws {
        guard panel == nil, canSwitchEditor, let index = shelves.firstIndex(where: { $0.id == library.id }),
              shelves[index].mode.writable else { throw WritingPolicy.organizationUnavailable }
        let live = shelves[index].library
        guard !live.hierarchical, live.root == library.root, live.revision == library.revision else {
            throw WritingPolicy.organizationUnavailable
        }
        inProgress = true
        defer { inProgress = false }
        guard LibraryLayoutPrompt.confirmUpgrade(live) else { return }
        try Task.checkCancellation()
        let updated = try await Task.detached(priority: .userInitiated) {
            try LibraryStore.upgradeLayout(in: live)
        }.value
        guard let target = shelves.firstIndex(where: { $0.id == live.id && $0.library.root == live.root }) else {
            throw WritingPolicy.organizationUnavailable
        }
        shelves[target].library = updated
        search(prefer: current, afterInlineEdit: true)
        notify(LibraryLayoutPrompt.upgraded)
        Desktop.log.info("Upgraded library layout, documents: \(updated.documents.count, privacy: .public)")
    }

    func organize(_ change: LibraryChange, in library: Library) async throws {
        guard canSwitchEditor, let shelf = writable.first(where: { $0.id == library.id }),
              shelf.library.root == library.root,
              shelf.library.revision == library.revision else { throw WritingPolicy.organizationUnavailable }
        inProgress = true
        defer { inProgress = false }
        let policy: ImageMovePolicy
        do { policy = try await LibraryLayoutPrompt.Change.organize(change).decision(in: shelf.library) }
        catch is LibraryLayoutPrompt.Cancelled {
            notify(LibraryLayoutPrompt.cancelledMove)
            return
        }
        let tabs = editorTabs.filter { !$0.isReadOnly && $0.key.library == library.id }
        for tab in tabs { await tab.pauseOrganization() }
        defer { for tab in tabs { tab.resumeOrganization() } }
        await draftWrites.acquire()
        defer { draftWrites.release() }
        let snapshots = tabs.map(OrganizationCommit.Editor.init)
        let archive = drafts
        let result = try await Task.detached(priority: .userInitiated) {
            try OrganizationCommit.apply(change, in: shelf.library, editors: snapshots, drafts: archive,
                                         imagePolicy: policy)
        }.value
        guard let index = shelves.firstIndex(where: { $0.id == library.id }) else { throw Problem("知识库已移除。") }
        drafts = result.drafts
        for (tab, snapshot) in zip(tabs, snapshots) {
            if let update = result.updates[tab.id] {
                tab.adoptOrganization(update, snapshot: snapshot, archive: drafts, failed: result.draftFailure)
            }
        }
        shelves[index].library = result.library
        if result.draftFailure { errorMessage = WritingPolicy.organizationWriteFailed }
        var destination = scope
        let message: String
        switch change {
        case .editFolder(let id, _):
            destination = .folder(library.id, id)
            message = "文件夹首页已更新"
        case .orderFolders:
            message = "同级文件夹顺序已保存"
        case .orderDocuments(let folder, _):
            if showingHome { setFolderOrder(.manual, in: .place(library.id, folder)) }
            else { update { $0.order = .manual } }
            message = "同级文档顺序已保存"
        case .create(let folder):
            destination = .folder(library.id, folder.id)
            message = "已新建「\(folder.name)」"
        case .rename(let id, _), .moveFolder(let id, _):
            destination = .folder(library.id, id)
            message = "文件夹已更新"
        case .removeEmpty(let id):
            destination = .place(library.id, library.folders.first { $0.id == id }?.parentID)
            message = "已移除空文件夹"
        case .renameLibrary:
            destination = .library(library.id)
            message = "知识库名称已更新，磁盘路径未改变"
        case .moveDocuments(let ids, let folder):
            if !showingHome { destination = .place(library.id, folder) }
            message = "已移动 \(ids.count) 篇文档"
        case .renameTag(_, let label):
            destination = .library(library.id)
            message = "标签已更新为「\(label)」"
        case .deleteTag(let label):
            destination = .library(library.id)
            message = "已从本库移除标签「\(label)」"
        case .addTags(let ids, _), .removeTags(let ids, _):
            message = "已更新 \(ids.count) 篇文档的标签"
        }
        panel = nil
        if case .create = change, activeEditorID != nil {
            search(prefer: current)
            notify(message)
            return
        }
        setScope(destination, surface: showingHome ? .home : .directory)
        if case .renameTag(_, let label) = change {
            let actual = indexes[library.id]?.tags.first { Organization.key($0.name) == Organization.key(label.clean) }
            if let actual { chooseTag(actual.name) }
        }
        notify(message)
    }

    func drop(_ transfers: [DocumentTransfer], on shelf: Shelf, folder: UUID?) -> Bool {
        guard panel == nil, !inProgress, transfers.count == 1, let transfer = transfers.first else { return false }
        do {
            let change = try transfer.change(in: shelf, folder: folder)
            Task {
                do { try await organize(change, in: shelf.library) }
                catch { report(error) }
            }
            return true
        } catch { report(error); return false }
    }

    func receive(_ urls: [URL]) {
        guard panel == nil, !inProgress, let first = urls.first else { return }
        guard urls.count <= Policy.maxBatchFiles, urls.allSatisfy({ $0.isFileURL }) else {
            errorMessage = "仅支持本地文件和文件夹，每批最多 \(Policy.maxBatchFiles) 份。"
            return
        }
        if urls.count == FolderOpeningUI.single, first.hasDirectoryPath {
            panel = .openFolder(first)
        } else if urls.count == 1 && !first.hasDirectoryPath {
            newDocument(files: urls)
        } else {
            panel = .importPreview(urls)
        }
    }

    private func targetLibrary(_ id: UUID, _ folder: UUID?) throws -> Library {
        guard !inProgress, let shelf = writable.first(where: { $0.id == id }),
              folder == nil || shelf.library.folders.contains(where: { $0.id == folder }) else {
            throw Problem("目标文件夹不可用，或该知识库只读。")
        }
        return shelf.library
    }

    func combineImport(files: [URL], libraryID: UUID, folderID: UUID?, tags: [String]) throws {
        let library = try targetLibrary(libraryID, folderID)
        guard let first = files.first, files.count <= Policy.maxFiles,
              files.allSatisfy({ $0.isFileURL && !$0.hasDirectoryPath && Policy.extensions.contains($0.pathExtension.lowercased()) })
        else { throw Problem("所选文件格式无效或数量超过 \(Policy.maxFiles) 份。") }
        let name = String(first.deletingPathExtension().lastPathComponent.prefix(Policy.maxName)).clean
        openEditor(library, Document(title: name, body: "", folderID: folderID, tags: try Organization.tags(tags)), files)
    }

    func importBatch(_ files: [ImportFile], libraryID: UUID, folderID: UUID?, tags: [String],
                     collectPictures: Bool = false) async throws {
        let library = try targetLibrary(libraryID, folderID)
        inProgress = true
        defer { inProgress = false }
        let updated = try await Task.detached(priority: .userInitiated) {
            try LibraryStore.importFiles(files, into: library, folderID: folderID, tags: tags, collectPictures: collectPictures)
        }.value
        guard let index = shelves.firstIndex(where: { $0.id == libraryID }) else { throw Problem("目标知识库已移除。") }
        shelves[index].library = updated
        let count = updated.documents.count - library.documents.count
        let skipped = files.count - count
        let added = updated.documents.prefix(count)
        var destination = folderID
        if let first = added.first, added.allSatisfy({ $0.folderID == first.folderID }) { destination = first.folderID }
        panel = nil
        if activeEditorID != nil { search(prefer: current) }
        else { setScope(.place(libraryID, destination), surface: showingHome ? .home : .directory) }
        if collectPictures, skipped > .zero {
            notify(ImagePaste.importResult(count, remaining: skipped))
        } else { notify("已导入 \(count) 篇文档" + (skipped > 0 ? "，跳过 \(skipped) 份重复资料" : "")) }
    }
}

extension Workspace {
    func publication(for id: UUID, folderID: UUID?) -> PublicationRecord? {
        publications?.record(for: id, folderID: folderID)
    }

    func publicationSource(_ record: PublicationRecord) -> Shelf? {
        guard let shelf = writable.first(where: { $0.id == record.sourceID && $0.library.root.path == record.sourcePath }) else { return nil }
        if let folder = record.folderID, indexes[shelf.id]?.byID[folder] == nil { return nil }
        return shelf
    }

    private func publicationContext(_ library: Library, folderID: UUID?) throws -> (PublicationStore, [Mount]) {
        guard !inProgress, let shelf = writable.first(where: { $0.id == library.id }),
              shelf.library.root == library.root, shelf.library.revision == library.revision,
              folderID == nil || library.folders.contains(where: { $0.id == folderID })
        else { throw PublicationPolicy.changed }
        guard !invalidSettings, let publications else { throw PublicationPolicy.unavailable }
        let reserved = shelves.filter { $0.mode == .local || $0.mode == .example }.map(\.mount)
        return (publications, local.mounts + reserved)
    }

    func preparePublication(_ shelf: Shelf, folderID: UUID?, to url: URL) async throws -> PublicationPlan {
        guard shelf.mode.writable else { throw PublicationPolicy.changed }
        let (store, mounts) = try publicationContext(shelf.library, folderID: folderID)
        publicationPreview = nil
        inProgress = true
        defer { inProgress = false }
        do {
            let (plan, reconciled) = try await Task.detached(priority: .userInitiated) {
                let plan = try store.prepare(shelf.library, folderID: folderID, to: url, mounts: mounts)
                return (plan, try store.reconciled(with: plan))
            }.value
            publications = reconciled
            try Task.checkCancellation()
            publicationPreview = plan.preview.revision
            PublicationPolicy.log.info("Prepared publication, documents: \(plan.preview.documents.count, privacy: .public)")
            return plan
        } catch {
            PublicationPolicy.log.error("Publication preview rejected")
            throw error
        }
    }

    func commitPublication(_ plan: PublicationPlan) async throws {
        guard publicationPreview == plan.preview.revision else { throw PublicationPolicy.stale }
        let (store, mounts) = try publicationContext(plan.source, folderID: plan.folderID)
        publicationPreview = nil
        inProgress = true
        defer { inProgress = false }
        let baseline = local.baselines?.first { $0.libraryID == plan.preview.id }
        do {
            let (result, changes) = try await Task.detached(priority: .userInitiated) {
                let result = try store.commit(plan, mounts: mounts)
                return (result, baseline?.changeCount(in: result.library))
            }.value
            publications = result.store
            let target = result.library
            if let index = shelves.firstIndex(where: { $0.mode == .readOnly && $0.id == target.id &&
                    $0.library.root.path == target.root.path }) {
                shelves[index].library = target
                subscriptionCounts[target.id] = changes
                search()
            }
            panel = nil
            if result.store.record(for: plan.source.id, folderID: plan.folderID)?.pending == true {
                errorMessage = "共享库已更新。本机记录待核实，下次预览将检查目标版本。"
            } else {
                notify("已发布「\(target.name)」· \(target.documents.count) 篇文档")
            }
            PublicationPolicy.log.info("Publication succeeded, documents: \(target.documents.count, privacy: .public)")
        } catch {
            publications = try? PublicationStore.load()
            PublicationPolicy.log.error("Publication failed, reloaded local archive")
            throw error
        }
    }

    func forgetPublication(_ record: PublicationRecord) throws {
        guard !inProgress, let store = publications else { throw PublicationPolicy.unavailable }
        publications = try store.forgetting(record)
        publicationPreview = nil
    }
}

extension Workspace {
    // A writer owns the whole read-check-write cycle. Hand the lock directly
    // to the next tab so two completed saves cannot reinstall an older store.
    func replaceDraft(_ prior: DraftRecord?, with next: DraftRecord?, afterCommit: Bool = false) async throws {
        await draftWrites.acquire()
        defer { draftWrites.release() }
        guard let store = drafts else { throw DraftPolicy.unavailable }
        guard let id = prior?.id ?? next?.id, next == nil || id == next?.id,
              store.items.first(where: { $0.id == id }) == prior else { throw DraftPolicy.stale }
        drafts = try await Task.detached(priority: .utility) {
            if let next { return try store.saving(next, replacingCommitted: afterCommit ? prior : nil) }
            return try store.removing(id)
        }.value
    }

    func continueDraft(_ record: DraftRecord, asCopyIn copyID: UUID? = nil) async throws {
        guard case .drafts = panel, !inProgress, !changingDrafts,
              drafts?.items.contains(record) == true else { throw DraftPolicy.stale }
        guard let shelf = writable.first(where: { $0.id == (copyID ?? record.libraryID) }) else { throw DraftPolicy.changed }
        let library = shelf.library
        if copyID != nil {
            let source = writable.first(where: { $0.id == record.libraryID })?.library
            let detached = try await Task.detached(priority: .userInitiated) {
                try record.preparingCopy(from: source)
            }.value
            guard case .drafts = panel, !inProgress, !changingDrafts, drafts?.items.contains(record) == true,
                  !Task.isCancelled else { throw DraftPolicy.stale }
            let blank = Document(title: "", body: "")
            openEditor(library, blank, [], recovered: detached, asCopy: true)
        } else {
            guard let original = record.original(in: library) else { throw DraftPolicy.changed }
            openEditor(library, original, [], recovered: record)
        }
    }
}
