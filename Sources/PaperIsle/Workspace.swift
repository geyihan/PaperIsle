import SwiftUI
import Combine
import IsleCore
import IsleStorage
import UniformTypeIdentifiers
import OSLog
import os

enum Panel: Identifiable {
    case drafts(EntryKey?)
    case tags(Shelf)
    case quickOpen
    case planner(PlanItem?, startToday: Bool = false)
    case companion(OmniCompanionRequest)
    case board(Shelf, UUID?)
    case advancedSearch, saveSearch
    case semanticSearch(EntryKey?)
    case citationReview
    case libraryQuestion
    case mcp
    case recovery
    case backup(Shelf?)
    case migration(Library)
    case recognition(OCRScope)
    case capture(Clipping, existing: Bool, context: ClippingLocation? = nil)
    case clippings(EntryKey?, focus: UUID? = nil)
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
        case .planner: return "planner"
        case .companion: return "companion"
        case .board: return "board"
        case .advancedSearch: return "advancedSearch"
        case .semanticSearch: return "semanticSearch"
        case .citationReview: return CitationUI.panelID
        case .libraryQuestion: return QuestionUI.panelID
        case .saveSearch: return "saveSearch"
        case .mcp: return "mcp"
        case .recovery: return "recovery"
        case .backup: return "backup"
        case .migration(let library): return MigrationUI.panel + library.id.uuidString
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
    var retryMarkdown = Set<UUID>()
    var addedBaselines = false
    var publications: PublicationStore?
    var drafts: DraftStore?

    static func load(files: WorkspaceFiles, reader: any LibraryReading.Type = LibraryStore.self,
                     preserving previous: [Shelf] = []) throws -> Self {
        var result = Boot()
        let fs = FileManager.default
        try fs.createDirectory(at: files.home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do { result.drafts = try DraftStore.load(home: files.home) }
        catch { result.issues.append(error.localizedDescription) }
        do { result.publications = try PublicationStore.load(home: files.home) }
        catch { result.issues.append(error.localizedDescription) }
        do { result.state = try LocalState.read(from: files.settings) } catch {
            result.corrupt = true
            result.issues.append("本机设置无法读取，原文件已保留。")
        }
        do {
            let library = fs.fileExists(atPath: files.myLibrary.path)
                ? try reader.load(at: files.myLibrary)
                : try LibraryStore.create(at: files.myLibrary, name: Desktop.myName, hierarchical: true)
            result.shelves.append(.init(library: library, mode: .local))
        } catch { result.issues.append("\(Desktop.myName) · \(error.localizedDescription)") }
        for mount in result.state.mounts {
            let last = previous.first { $0.mount == mount && $0.library.markdownNative }
            do {
                var library = try reader.load(at: mount.url)
                guard library.id == mount.id, !result.shelves.contains(where: { $0.id == mount.id })
                else { throw Problem("文件夹与原挂载的知识库不一致。") }
                if let last {
                    switch MarkdownScanDecision.check(library, against: last.library) {
                    case .rejected: throw Problem(MarkdownWatchPolicy.replaced)
                    case .settle:
                        library = last.library
                        result.retryMarkdown.insert(mount.id)
                    case .apply, .unchanged: break
                    }
                }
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
            } catch {
                if let last, !result.shelves.contains(where: { $0.id == mount.id }) {
                    result.shelves.append(last)
                    result.retryMarkdown.insert(mount.id)
                }
                result.issues.append("\(mount.url.lastPathComponent) · \(error.localizedDescription)")
            }
        }
        if result.state.examples, let example = Bundle.main.resourceURL?.appending(path: Desktop.sampleFolder),
           fs.fileExists(atPath: example.path) {
            do {
                let library = try reader.load(at: example)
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
    let preferencesWindow = PreferencesWindow()
    let editors = WorkspaceEditors()
    let files: WorkspaceFiles
    let selection: WorkspaceSelection

    init(files: WorkspaceFiles = Desktop.files) {
        self.files = files
        selection = WorkspaceSelection(database: LibraryDatabase(url: files.database))
        readingHistory = ReadingHistory(file: files.home.appending(path: ReadingPolicy.historyName))
        clippings = ClippingStore(file: files.home.appending(path: ClippingPolicy.fileName))
        // The first SwiftUI body runs before the window's launch task.
        // Assign the field directly: the public appearance setter saves to disk.
        do { local.appearance = try LocalState.launchAppearance(from: files.settings) }
        catch { Desktop.log.warning("Opening appearance unavailable, awaiting full settings load") }
    }

    private(set) lazy var calendarSync = CalendarSyncController(model: self)
    var calendarWorkspaceReady: Bool { settingsPhase == .ready }
    var settingsReadinessCode: SettingsDiagnosticReadiness {
        switch settingsPhase {
        case .loading: .loading
        case .ready: .ready
        case .invalid: .invalid
        }
    }

    private(set) lazy var planner = WorkspacePlanner(home: files.home, read: { [weak self] trigger in
        guard let self else { throw CancellationError() }
        return try await self.readOmni(trigger)
    }, canAccess: { [weak self] in self?.omniEnabled == true },
       writeActivity: { [weak self] in self?.updateOmniRefresh() })

    var citationCache = CitationCache()
    @Published private(set) var shelves: [Shelf] = [] {
        didSet {
            if oldValue.map(\.mount) != shelves.map(\.mount) { citationCache = CitationCache() }
            pruneReadOnlyTabs()
            selection.synchronize(shelves, reload: reloading)
            editors.checkSources(in: shelves)
            reconcileReference()
            selection.refreshIndex(shelves)
            recognition.synchronize(shelves, reload: reloading)
            markdownMonitor.synchronize(shelves)
        }
    }
    private var reloading = false
    lazy var markdownMonitor = MarkdownMonitor(self)
    // A reader-owned writing sheet can contain edits that are not in any editor tab.
    weak var writingReader: ReadingSession?
    @Published private(set) var markdownNotices = [UUID: String]()
    private var identityHints = [EntryKey: [UUID]]()
    private(set) lazy var recognition = OCRService(cache: OCRCache(home: files.home), changed: { [weak self] in
        self?.recognitionDidChange()
    })
    var activeReader: Entry? {
        guard !showingPlannerHome else { return nil }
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
    @Published private(set) var publications: PublicationStore?
    private var publicationPreview: UUID?
    private var changingDrafts: Bool { editors.draftWrites.busy }
    @Published private(set) var subscriptionCounts = [UUID: Int]()
    var filters: LibraryFilter {
        get { selection.filters }
        set {
            guard selection.filters != newValue else { return }
            selection.filters = newValue
            checked.removeAll()
            search()
        }
    }
    var folderArticles: [Entry] {
        guard showingHome, selection.folderResultScope == scope, let first = results.first, let shelf = scopedShelf,
              first.library.id == shelf.id, first.library.root == shelf.library.root,
              first.library.revision == shelf.library.revision, first.mode == shelf.mode else { return [] }
        return results
    }
    @Published private(set) var local = LocalState()
    var query: String {
        get { selection.query }
        set {
            guard selection.query != newValue else { return }
            selection.query = newValue
            checked.removeAll()
            selection.relevance = true
            search(delay: true)
        }
    }
    let articleVisits = WorkspaceVisits()
    let readingHistory: ReadingHistory
    let clippings: ClippingStore
    let captureSelection = PassthroughSubject<Void, Never>()
    @Published var clippingTarget: ClippingTarget?
    var editingTemplate = false
    @Published var writingClipping = false
    let readingActions = PassthroughSubject<ReadingAction, Never>()
    func preferFocus(_ enabled: Bool) {
        if !browsing, selected != nil { selection.focus = enabled }
        if local.lastFocus != enabled { update { $0.lastFocus = enabled } }
    }
    @Published private var presentedPanel: Panel?
    var panel: Panel? {
        get { presentedPanel }
        set {
            // Menu commands can replace a sheet without an interactive dismissal.
            if case .mcp = presentedPanel, mcpReviewPending { return }
            if newValue != nil, showingPlannerHome {
                guard !plannerHomeLocked else { return }
                // A nested planner sheet can attach before its presentation
                // state reaches the workspace. Keep its input and focus intact.
                if case .quickOpen = newValue, plannerHomeHasSheet { return }
                // Planner-related sheets share the same store and foreground refresh owner.
                switch newValue {
                case .planner, .companion, .taskLinks: finishPlannerHome()
                default: break
                }
            }
            // A one-shot palette jump belongs only to the planner sheet it
            // just requested, even if dismissed before its first appearance.
            switch newValue {
            case .planner(nil, false): break
            default: planner.quickRequest = nil
            }
            presentedPanel = newValue
            updateOmniRefresh()
        }
    }
    @Published var removal: Entry?
    @Published var errorMessage: String?
    @Published var inProgress = false { didSet { updateOmniRefresh() } }
    @Published var mcpReviewPending = false
    @Published var started = false
    @Published var status: String?
    @Published var requestSearch: UUID?
    private var pending: ReadingDestination?
    private enum SettingsPhase { case loading, ready, invalid }
    private var settingsPhase = SettingsPhase.loading
    private var clearMessage: Task<Void, Never>?

    var selected: Entry? { selection.article ?? results.first { $0.id == current } }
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
        guard canSwitchEditor, writingReader?.writing == nil, editors.draftWrites.reserve() else { return }
        inProgress = true
        Task {
            var previewAfterLaunch: OmniCompanionRoute?
            defer {
                inProgress = false
                editors.draftWrites.release()
                if calendarWorkspaceReady, files.home == Desktop.home { calendarSync.start() }
                if let route = previewAfterLaunch { inspectCompanion(route) }
            }
            do {
                await articleVisits.flushForReload()
                let mounted = shelves
                let (boot, hints) = try await Task.detached(priority: .userInitiated) { [files] in
                    let boot = try Boot.load(files: files, preserving: mounted)
                    var hints = [EntryKey: [UUID]]()
                    for shelf in boot.shelves where shelf.mode.writable && !shelf.library.pendingIdentities.isEmpty {
                        guard let prior = mounted.first(where: { $0.mount == shelf.mount })?.library else { continue }
                        let proposals = try MarkdownIdentityHints.proposals(prior: prior, current: shelf.library)
                        for (id, choices) in proposals {
                            hints[EntryKey(library: shelf.id, document: id)] = choices
                        }
                    }
                    return (boot, hints)
                }.value
                let pendingKeys = Set(boot.shelves.flatMap { shelf in
                    shelf.library.pendingIdentities.keys.map { EntryKey(library: shelf.id, document: $0) }
                })
                identityHints = identityHints.filter { pendingKeys.contains($0.key) }
                identityHints.merge(hints) { _, new in new }
                let firstLoad = shelves.isEmpty
                reloading = true
                for next in boot.shelves where next.library.markdownNative {
                    if let old = mounted.first(where: { $0.mount == next.mount }),
                       old.library.revision != next.library.revision {
                        tabState.refreshMarkdown(from: old, to: next, model: self)
                    }
                }
                shelves = boot.shelves
                for id in boot.retryMarkdown { markdownMonitor.signal(id) }
                reloading = false
                // A damaged non-visual preference must not change the window
                // palette or allow the partial settings to replace the file.
                local = boot.corrupt ? LocalState(appearance: local.appearance) : boot.state
                publicationPreview = nil
                publications = boot.publications
                editors.drafts = boot.drafts
                settingsPhase = boot.corrupt ? .invalid : .ready
                subscriptionCounts = boot.updates.merging(subscriptionCounts.filter { boot.retryMarkdown.contains($0.key) }) { _, old in old }
                if boot.addedBaselines && settingsPhase == .ready { update { _ in } }
                if firstLoad {
                    if let restored = local.openFolders {
                        expanded = restored
                    } else if let example = shelves.first(where: { $0.mode == .example }) {
                        expanded.insert(.library(example.id))
                    }
                    selection.focus = local.prefersFocus
                    if let restored = local.lastBrowse {
                        selection.scope = restored
                        selection.surface = local.restoredSurface
                        selection.browsing = true
                        selection.focus = false
                    } else if local.last == nil {
                        selection.browsing = true
                        selection.focus = false
                    } else if let last = local.last,
                              let doc = shelves.first(where: { $0.id == last.library })?.library.documents.first(where: { $0.id == last.document }),
                              let folder = doc.folderID {
                        selection.scope = .folder(last.library, folder)
                    }
                }
                if !boot.issues.isEmpty { errorMessage = boot.issues.joined(separator: "\n") }
                // An active filter must never widen to a parent or every library during a refresh.
                if !hasConditions {
                    if case .smart(let id) = scope, local.rules?.contains(where: { $0.id == id }) != true { selection.scope = .all }
                    if let id = scope.libraryID {
                        if indexes[id] == nil { selection.scope = .all }
                        else if let folder = scope.folderID, indexes[id]?.byID[folder] == nil { selection.scope = .library(id) }
                    }
                }
                if !surface.accepts(scope) { selection.surface = .directory }
                if let recentLibraryID, indexes[recentLibraryID] == nil { self.recentLibraryID = nil }
                expandPath()
                checked.removeAll()
                if openingWindow {
                    openingWindow = false
                    restoreEditorTabs()
                }
                if let target = pending {
                    pending = nil
                    if case .companion(let route) = target {
                        search(prefer: current ?? local.last)
                        previewAfterLaunch = route
                    } else { follow(target) }
                } else { search(prefer: current ?? local.last) }
                Desktop.log.info("Loaded \(boot.shelves.count, privacy: .public) libraries")
            } catch {
                if case .companion = pending { pending = nil }
                report(error)
            }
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

    func markdownNotice(_ value: String?, id: UUID) {
        guard markdownNotices[id] != value else { return }
        citationCache = CitationCache()
        markdownNotices[id] = value
        if let value { notify(value) }
    }

    func canRefreshMarkdown(_ id: UUID) -> Bool {
        canSwitchEditor && !changingDrafts && panel == nil && writingReader?.writing == nil &&
            !editorTabs.contains(where: { $0.key.library == id && $0.pendingInput })
    }

    func applyMarkdown(_ result: MarkdownRefresh, to mount: Mount) {
        guard let i = shelves.firstIndex(where: { $0.mount == mount }) else { return }
        let prior = shelves[i], library = result.library
        let next = Shelf(library: library, mode: mount.mode)
        guard next.mount == mount, library.markdownNative, prior.library.markdownNative else { return }
        // No suspension between inspecting the open tabs and publishing their new snapshot.
        tabState.refreshMarkdown(from: prior, to: next, model: self)
        identityHints = identityHints.filter { $0.key.library != mount.id || library.pendingIdentities[$0.key.document] != nil }
        for (id, choices) in result.hints where mount.mode.writable {
            identityHints[EntryKey(library: mount.id, document: id)] = choices
        }
        shelves[i] = next
        if mount.mode == .readOnly,
           let baseline = local.baselines?.first(where: { $0.libraryID == mount.id }) {
            subscriptionCounts[mount.id] = baseline.changeCount(in: library)
        }
        if !hasConditions, scope.libraryID == mount.id, let folder = scope.folderID,
           indexes[mount.id]?.byID[folder] == nil { selection.scope = .library(mount.id) }
        checked = checked.filter { $0.library != mount.id }
        search(prefer: current, afterInlineEdit: true)
        if editorTabs.contains(where: { $0.key.library == mount.id && $0.sourceChanged && $0.needsDecision }) {
            notify(MarkdownWatchPolicy.changed)
        }
        Desktop.log.info("Applied external Markdown snapshot, documents: \(library.documents.count, privacy: .public)")
    }

    func downloadMarkdown(_ mount: Mount) async {
        guard !inProgress, shelves.contains(where: { $0.mount == mount && $0.library.markdownNative }) else { return }
        inProgress = true
        defer { inProgress = false }
        do {
            let requested = try await Task.detached(priority: .userInitiated) {
                try LibraryStore.requestMarkdownDownload(at: mount.url, expectedID: mount.id)
            }.value
            if requested { markdownNotice(MarkdownWatchPolicy.waiting, id: mount.id) }
            markdownMonitor.signal(mount.id)
        } catch { report(error) }
    }

    func restoreBrowser(_ page: BrowsePage) {
        guard page.valid(shelves: shelves, indexes: indexes, rules: local.rules ?? []) else { return }
        guard leaveEditorForBrowsing() else { return }
        if trailStop == .page(page) { return }
        if restoreFolderArticle(page) { return }
        selection.restore(page)
        if let key = page.reader { selection.article = articleForHistory(key) }
        expandPath()
        search(prefer: page.reader, restoring: page)
    }

    func setScope(_ newValue: Scope, surface next: BrowserSurface = .directory,
                  filter: LibraryFilter = .init(), text: String = "") {
        guard leaveEditorForBrowsing() else { return }
        selection.open(newValue, on: next, filter: filter, text: text)
        expandPath()
        search()
    }

    // Return may arrive during the debounce window. Only this request may auto-open.
    @discardableResult func submitSearch() -> Bool {
        guard panel == nil, activeEditorID == nil, !query.clean.isEmpty, queryIssue == nil else { return false }
        if selection.search.requestSubmit() { return true }
        guard let key = results.first?.id else { return false }
        choose(key)
        return true
    }

    var readingDestination: EntryKey? {
        guard !showingPlannerHome else { return nil }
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
        guard !busySearching, results.contains(where: { $0.id == key }), closePlannerHome() else { return }
        if !browsing, key == current, searchHit(for: key)?.term.isEmpty == false {
            readingActions.send(.searchResult)
            return
        }
        selectForReading(key)
    }

    private func selectForReading(_ key: EntryKey) {
        if showingHome, let row = folderArticles.first(where: { $0.id == key }),
           let entry = folderArticle(row, preview: nil) {
            displayLibraryArticle(entry)
            return
        }
        selection.article = nil
        let opened = browsing || current != key
        if browsing { selection.focus = local.prefersFocus }
        selection.browsing = false
        checked.removeAll()
        selection.current = key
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

    func recordReadingVisit(_ key: EntryKey) {
        guard settingsPhase == .ready else { return }
        articleVisits.record(key, state: &local, url: files.settings) { [weak self] error in
            self?.report(error)
        }
    }

    func finishReading() {
        readingHistory.flush()
        guard settingsPhase == .ready else { return }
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
        switch settingsPhase {
        case .loading: throw Problem("本机设置尚未加载完成，请稍后再试。")
        case .invalid: throw Problem("本机设置损坏，已暂停更新设置以保护原文件。")
        case .ready: break
        }
        // A stale window must not restore an older grant while saving
        // unrelated presentation or navigation settings.
        try articleVisits.saveSettings(state, replacing: local, to: files.settings)
        local = state
    }

    func makeSettingsSnapshot() throws -> Data {
        guard settingsPhase == .ready else { throw Problem(SettingsSnapshotPolicy.Message.settingsLoading) }
        guard !inProgress else { throw Problem(SettingsSnapshotPolicy.Message.workspaceBusyExport) }
        let data = try SettingsSnapshot(state: local).encoded()
        _ = try SettingsSnapshot.decodeValidated(data, against: local)
        Desktop.log.info("Settings snapshot exported, bytes=\(data.count, privacy: .public)")
        return data
    }

    func previewSettingsSnapshot(_ data: Data) throws -> SettingsSnapshotPreview {
        guard settingsPhase == .ready else { throw Problem(SettingsSnapshotPolicy.Message.settingsLoading) }
        guard !inProgress else { throw Problem(SettingsSnapshotPolicy.Message.workspaceBusyPreview) }
        return try SettingsSnapshot.decodeValidated(data, against: local).preview(against: local)
    }

    @discardableResult
    func applySettingsSnapshot(_ data: Data) throws -> SettingsSnapshotPreview {
        guard settingsPhase == .ready else { throw Problem(SettingsSnapshotPolicy.Message.settingsLoading) }
        guard !inProgress else { throw Problem(SettingsSnapshotPolicy.Message.workspaceBusyApply) }
        let snapshot = try SettingsSnapshot.decodeValidated(data, against: local)
        let preview = snapshot.preview(against: local)
        let candidate = snapshot.applying(to: local)
        try persist(candidate)
        Desktop.log.info("Settings snapshot applied, changed sections=\(preview.changedCount, privacy: .public)")
        return preview
    }

    func settingsDiagnostics() -> SettingsDiagnosticReport {
        SettingsDiagnosticReport(workspace: self)
    }

    func reloadFolderOrder(in scope: Scope) {
        if showingHome && self.scope == scope { search() }
    }

    var companionEnabled: Bool { settingsPhase == .ready && omniEnabled }

    func openURL(_ url: URL) {
        guard let target = ReadingDestination(url) else { errorMessage = "纸屿链接格式无效。"; return }
        guard panel == nil, !plannerHomeLocked, !plannerHomeHasSheet else {
            errorMessage = "请先结束当前操作，再打开回链。"
            return
        }
        if !started || (inProgress && shelves.isEmpty) {
            if case .companion = pending { notify(OmniCompanionRequest.busy); return }
            if case .companion = target, pending != nil { notify(OmniCompanionRequest.busy); return }
            pending = target
            launch()
            return
        }
        guard !inProgress else { errorMessage = "知识库正忙，请稍后再打开链接。"; return }
        follow(target)
    }

    func navigate(_ key: EntryKey, recordVisit: Bool = true) {
        guard leaveEditorForBrowsing() else { return }
        guard let doc = shelves.first(where: { $0.id == key.library })?.library.documents.first(where: { $0.id == key.document })
        else { errorMessage = "回链文档暂不可用，请检查相关知识库是否已挂载。"; search(); return }
        if recordVisit { selectForReading(key) }
        else if browsing { selection.focus = local.prefersFocus }
        selection.navigate(to: key, folder: doc.folderID)
        expandPath()
        search(prefer: key)
    }

    // User commands must leave an embedded planner form in place. A planner
    // report explicitly handed to openEditor has its own validation.
    var canStartDocument: Bool { !inProgress && panel == nil && !plannerHomeLocked }

    func newDocument(files: [URL] = []) {
        guard canStartDocument, !plannerHomeHasSheet else { return }
        guard let destination = commandDestination.creation else { rejectInvalidDestination(); return }
        newDocument(at: destination, files: files)
    }

    func newDocument(at destination: CommandDestination.Creation, files: [URL]) {
        guard canStartDocument, !plannerHomeHasSheet, destination.shelf.mode.writable else { return }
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
        } else if hasArticleDraft(entry.id) {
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
            guard !editor.isReadOnly, editors.permitsSave(editor), editor.key == key else { throw WritingPolicy.stale }
        } else if self.editor(for: key) != nil { throw TabPolicy.inUse }
        let destination: CommitDestination = editor == nil ? .reader("文档已保存") : .stay
        try await commitDocument(document.id, in: library, destination: destination, finishing: draft,
                                 imageChange: .save(document, removing: removedIDs)) { [home = self.files.home] policy in
            try DocumentHistory.save(document, in: library, importing: files, removing: removedIDs,
                                     images: images, imagePolicy: policy, at: home)
        }
    }

    /// Commit without navigating away from the independent link confirmation.
    func saveCompanionNote(_ document: Document, shelf: Shelf, permit: OmniAutomation.Permit) async throws {
        guard !changingDrafts, permit.current, companionEnabled, shelf.mode.writable,
              markdownNotices[shelf.id] == nil, writable.contains(where: { $0.mount == shelf.mount }),
              !shelf.library.documents.contains(where: { $0.id == document.id }),
              document.sources.isEmpty, document.references.isEmpty, document.folderID == nil
        else { throw WritingPolicy.stale }
        let checkPlan = plans.reviewRevisionCheck(), checkLinks = taskLinks.reviewRevisionCheck()
        let stamp = MaterialReviewStamp(self, customer: nil)
        try await commitDocument(document.id, in: shelf.library, destination: .stay,
                                 imageChange: .save(document, removing: [])) { [files] policy in
            try checkPlan()
            try checkLinks()
            try stamp.checkAccess(files)
            guard permit.current else { throw WritingPolicy.stale }
            return try DocumentHistory.save(document, in: shelf.library, imagePolicy: policy, at: files.home)
        }
    }

    func createMeetingNote(_ note: MeetingNote, book: MeetingBook,
                           verify: @escaping @Sendable () throws -> Void) async throws {
        guard !changingDrafts, let shelf = writable.first(where: { $0.id == note.key.library }),
              files.home == book.home, markdownNotices[shelf.id] == nil else { throw MeetingNotePolicy.unavailable }
        let document = try note.document(in: shelf)
        try await commitDocument(document.id, in: shelf.library, destination: .stay,
                                 imageChange: .save(document, removing: [])) { policy in
            try verify()
            try book.check()
            return try DocumentHistory.save(document, in: shelf.library, imagePolicy: policy, at: book.home)
        }
    }

    /// Save a new local focus note without navigating away or consuming an
    /// editor draft. Linking the note remains a separate explicit operation.
    func saveFocusOutput(_ document: Document, in library: Library,
                         verify: @escaping @Sendable () throws -> Void) async throws {
        try Task.checkCancellation()
        guard settingsPhase == .ready, !changingDrafts, markdownNotices[library.id] == nil,
              let shelf = writable.first(where: { $0.mode == .local && $0.id == library.id }),
              shelf.library.revision == library.revision,
              shelf.library.root.path.utf8.elementsEqual(library.root.path.utf8),
              !shelf.library.documents.contains(where: { $0.id == document.id }),
              document.sources.isEmpty, document.references.isEmpty, document.folderID == nil,
              document.tags.isEmpty, document.attributes.isEmpty, document.position == nil
        else { throw WritingPolicy.stale }
        let stamp = MaterialReviewStamp(self, customer: nil), files = self.files
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await commitDocument(document.id, in: shelf.library, destination: .stay,
                                     imageChange: .save(document, removing: [])) { policy in
                try LocalArchiveFile<DraftPolicy>(home: files.home).exclusively {
                    try verify()
                    let lease = try SettingsWriteLease.acquire(home: files.home)
                    defer { withExtendedLifetime(lease) {} }
                    try stamp.checkAccess(files)
                    try SettingsWriteLease.check(lease, home: files.home)
                    guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                    return try DocumentHistory.save(document, in: shelf.library, imagePolicy: policy, at: files.home)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    /// A confirmed action can change one checkbox or append to the exact
    /// edition shown. Resolve all other document fields from the live shelf.
    func saveVerifiedBody(_ body: String, source: SOPSource,
                          verify: @escaping @Sendable () throws -> Void) async throws {
        try Task.checkCancellation()
        guard settingsPhase == .ready, writable.contains(where: { $0.mount == source.mount })
        else { throw InlineEdit.stale }
        let stamp = MaterialReviewStamp(self, customer: nil), files = self.files
        try await MaterialReviewPage.background {
            try MarkdownPolicy.validate(body)
            let original = source.body.utf8
            let appended = body.utf8.starts(with: original) &&
                !String(decoding: body.utf8.dropFirst(original.count), as: UTF8.self).clean.isEmpty
            guard appended || ChecklistParser.isSingleToggle(from: source.body, to: body)
            else { throw SOPPreview.sourceChanged }
            try stamp.checkAccess(files)
        }
        try source.check(self)
        guard settingsPhase == .ready, markdownNotices[source.key.library] == nil,
              let entry = materialEntry(source.key), entry.mode.writable,
              entry.library.root.path.utf8.elementsEqual(source.mount.path.utf8)
        else { throw InlineEdit.stale }
        guard editor(for: source.key) == nil, editors.draftWrites.reserve() else { throw InlineEdit.busy }
        defer { editors.draftWrites.release() }
        var document = entry.doc
        document.body = body
        // The writer is detached. Forward cancellation only until the final
        // preflight, leaving publication and native Markdown readback intact.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await commitDocument(document.id, in: entry.library, destination: .stay,
                                     imageChange: .save(document, removing: [])) { [document] policy in
                // Other processes publish drafts and action bindings under this
                // directory lock. The history lock belongs to the document alone.
                try LocalArchiveFile<DraftPolicy>(home: files.home).exclusively {
                    guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                    var lease: LocalExclusiveLock?
                    defer { withExtendedLifetime(lease) {} }
                    return try DocumentHistory.save(document, in: entry.library, links: .preserve,
                                                    imagePolicy: policy, at: files.home) {
                        try verify()
                        let settings = try SettingsWriteLease.acquire(home: files.home)
                        lease = settings
                        try stamp.checkAccess(files)
                        try source.verifyDisk(home: files.home)
                        try stamp.checkAccess(files)
                        try SettingsWriteLease.check(settings, home: files.home)
                        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                        try Task.checkCancellation()
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    /// Keep the delivery sheet open. Only a separate, later action can link
    /// this new local note to a project.
    func saveCloseout(_ document: Document, source: CloseoutSource) async throws -> UUID {
        try Task.checkCancellation()
        let shelf = try source.check(self, saved: nil)
        guard document.id == source.key.document, !changingDrafts, document.sources.isEmpty,
              document.folderID == nil, document.tags.isEmpty, document.attributes.isEmpty,
              document.references.isEmpty, document.position == nil else { throw CloseoutUI.unavailable }
        let library = shelf.library
        try await commitDocument(document.id, in: library, destination: .stay,
                                 imageChange: .save(document, removing: [])) { policy in
            try source.verifyArchives()
            return try DocumentHistory.save(document, in: library, imagePolicy: policy, at: source.home)
        }
        guard let value = materialEntry(source.key), value.mode == .local,
              value.library.root == library.root, value.doc.title.utf8.elementsEqual(document.title.utf8),
              value.doc.body.utf8.elementsEqual(document.body.utf8) else { throw CloseoutUI.unavailable }
        return value.library.revision
    }

    /// Saves a cycle review Markdown export as an ordinary editable note in the
    /// user-selected writable library, preserving full history and revision checks (C09).
    func saveGoalReviewNote(_ document: Document, in libraryID: UUID,
                            verify: @escaping @Sendable () throws -> Void = {}) async throws -> EntryKey {
        try Task.checkCancellation()
        guard let shelf = writable.first(where: { $0.id == libraryID }) else {
            throw GoalReviewExportError.libraryUnavailable
        }
        let library = shelf.library
        let home = files.home
        try await commitDocument(document.id, in: library, destination: .stay,
                                 imageChange: .save(document, removing: [])) { policy in
            try verify()
            return try DocumentHistory.save(document, in: library, imagePolicy: policy, at: home)
        }
        let key = EntryKey(library: library.id, document: document.id)
        guard let value = materialEntry(key),
              value.library.root == library.root,
              value.doc.title.utf8.elementsEqual(document.title.utf8),
              value.doc.body.utf8.elementsEqual(document.body.utf8) else {
            throw GoalReviewExportError.libraryUnavailable
        }
        return key
    }

    func restoreHistory(_ record: DocumentHistory.Record, for entry: Entry) async throws {
        guard editor(for: entry.id) == nil else { throw TabPolicy.inUse }
        guard entry.mode.writable, record.key == entry.id else { throw Problem("文档只读或版本不匹配。") }
        try await commitDocument(entry.doc.id, in: entry.library, destination: .reader("历史版本已恢复，恢复前的内容已保留")) { [home = files.home] _ in
            try DocumentHistory.restore(record, in: entry.library, at: home)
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
        if library.markdownNative, case let .save(expected, _) = imageChange {
            // A competing writer can replace the just-published file before
            // readback. Never consume the local draft on that result.
            guard value.markdownNative, value.id == library.id, value.root == library.root,
                  let stored = value.documents.first(where: { $0.id == expected.id }),
                  stored.body.utf8.elementsEqual(expected.body.utf8),
                  stored.title == expected.title.clean, stored.folderID == expected.folderID,
                  stored.tags == (try Organization.tags(expected.tags)), stored.attributes == expected.attributes
            else {
                markdownMonitor.signal(library.id)
                throw WritingPolicy.stale
            }
        }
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

    func addLibrary(url: URL, create name: String? = nil, markdownNative: Bool = false, expecting restored: Library? = nil) async throws {
        guard !inProgress else { throw Problem("正在处理其他操作。") }
        guard restored == nil || (name == nil && restored?.root == url) else { throw BackupPlan.stale }
        if name != nil && local.mounts.count >= Desktop.maxMounts { throw Problem("挂载数量已达上限。") }
        inProgress = true
        defer { inProgress = false }
        let library = try await Task.detached(priority: .userInitiated) {
            if let name {
                if markdownNative { return try LibraryStore.createMarkdown(at: url, name: name) }
                return try LibraryStore.create(at: url, name: name, hierarchical: true)
            }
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
        if mount.mode == .editor,
           editorTabs.contains(where: { !$0.isReadOnly && $0.input.libraryID == mount.id }) {
            throw TabPolicy.inUse
        }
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
        guard let url = FilePanels.directory(FolderOpeningUI.mountPicker, action: FolderOpeningUI.mountAction) else { return }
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
        if libraryEditor != nil {
            endArticleEditing(returnToFolder: true)
            guard activeEditorID == nil else { return }
        }
        guard leaveEditorForBrowsing() else { return }
        if selection.article != nil, !results.contains(where: { $0.id == current }) {
            selection.current = results.first?.id
        }
        selection.focus = false
        selection.browsing = true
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
        selection.relevance = true
        search()
    }

    func orderBy(_ order: LibraryOrder) {
        selection.relevance = false
        update { $0.order = order }
        search()
    }

    func chooseTag(_ tag: String) {
        guard closePlannerHome() else { return }
        selection.focus = false
        selection.browsing = true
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

    func confirmMarkdownIdentity(_ candidate: UUID, in library: Library) async throws {
        guard panel == nil, canSwitchEditor, !inProgress,
              let title = library.pendingIdentities[candidate],
              let shelf = writable.first(where: { $0.id == library.id }),
              shelf.library.revision == library.revision, shelf.library.root == library.root else {
            throw WritingPolicy.organizationUnavailable
        }
        inProgress = true
        defer { inProgress = false }
        let document = library.documents.contains { $0.id == candidate }
        let key = EntryKey(library: library.id, document: candidate)
        let choice = try LibraryLayoutPrompt.confirmIdentity(title, document: document, missing: library.missingReferences,
                                                            candidates: identityHints[key] ?? [])
        guard choice.confirmed else { return }
        let updated = try await Task.detached(priority: .userInitiated) {
            try LibraryStore.confirmIdentity(candidate, in: library, restoring: choice.previous)
        }.value
        guard let target = shelves.firstIndex(where: { $0.id == library.id && $0.library.root == library.root })
        else { throw WritingPolicy.organizationUnavailable }
        shelves[target].library = updated
        search(prefer: current, afterInlineEdit: true)
        identityHints[key] = nil
        notify(LibraryLayoutPrompt.identitySaved)
    }

    func applyMigration(_ plan: LibraryMigration,
                        progress: @escaping @Sendable (LibraryMigration.Step) -> Void) async throws {
        let library = plan.library
        guard case .migration(let selected) = panel, selected.id == library.id, selected.root == library.root,
              selected.revision == library.revision, canSwitchEditor else { throw MigrationGate.editing }
        try requireMigrationReady(library)
        guard editors.draftWrites.reserve() else { throw MigrationGate.editing }
        inProgress = true
        defer { inProgress = false; editors.draftWrites.release() }
        let work = Task.detached(priority: .userInitiated) { [home = files.home] in
            try plan.run(progress: progress) {
                try MigrationGate.checkDraftsAndRevoke(library.id, home: home)
            }
        }
        let updated = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        // Commit won the race with cancellation. Publish the switched library
        // to its original shelf even if the sheet is already being dismissed.
        guard let index = shelves.firstIndex(where: { $0.id == library.id && $0.library.root == library.root }) else {
            throw WritingPolicy.organizationUnavailable
        }
        identityHints = identityHints.filter { $0.key.library != library.id }
        shelves[index].library = updated
        checked = checked.filter { $0.library != library.id }
        if scope.libraryID == library.id, let folder = scope.folderID, indexes[library.id]?.byID[folder] == nil {
            selection.scope = .library(library.id)
        }
        search(prefer: current, afterInlineEdit: true)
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
        await editors.draftWrites.acquire()
        defer { editors.draftWrites.release() }
        let snapshots = tabs.map(OrganizationCommit.Editor.init)
        let archive = drafts
        let result = try await Task.detached(priority: .userInitiated) {
            try OrganizationCommit.apply(change, in: shelf.library, editors: snapshots, drafts: archive,
                                         imagePolicy: policy)
        }.value
        guard let index = shelves.firstIndex(where: { $0.id == library.id }) else { throw Problem("知识库已移除。") }
        editors.drafts = result.drafts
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
        guard settingsPhase == .ready, let publications else { throw PublicationPolicy.unavailable }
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
            publications = try? PublicationStore.load(home: files.home)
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
    func continueDraft(_ record: DraftRecord, asCopyIn copyID: UUID? = nil) async throws {
        guard case .drafts(let preferred) = panel, !inProgress, !changingDrafts,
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
            let key = EntryKey(library: library.id, document: original.id)
            let inPlace = preferred == key && activeEditorID == nil && !browsing &&
                selected?.id == key && selected?.library.root == library.root && selected?.mode.writable == true
            let hadWriter = editor(for: key) != nil
            openEditor(library, original, [], recovered: record)
            if inPlace, let session = activeEditor, session.key == key, session.id == record.id, !session.isReadOnly {
                editors.libraryEditing = LibraryEditing(sessionID: session.id, temporary: !hadWriter)
            }
        }
    }
}
