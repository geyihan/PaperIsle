import Foundation
import Observation
import OSLog
import IsleCore

/// The browser owns its navigation and the most recent catalogue. Updating
/// filters during a single navigation must not enqueue intermediate searches.
@MainActor @Observable
final class WorkspaceSelection {
    var browseTrail = BrowseTrail()
    var folderExpansion = FolderExpansionState()
    let folderScrollMemory = FolderScrollMemory()
    var expanded = Set<Scope>()
    var checked = Set<EntryKey>()
    var recentLibraryID: UUID?
    // A folder preview or shortcut can name a document outside the direct
    // catalogue. Keep that reader separate from the parent folder's results.
    var article: Entry?
    var browsing = false {
        didSet { if browsing { article = nil } }
    }
    var focus = false
    var materialResult: (key: EntryKey, hit: SearchHit)?
    var current: EntryKey? {
        didSet {
            if current != oldValue { materialResult = nil }
            if let article, current != article.id { self.article = nil }
        }
    }
    var scope: Scope = .all {
        didSet { if scope != oldValue { invalidateResults() } }
    }
    var surface = BrowserSurface.directory
    var filters = LibraryFilter()
    var query = ""
    var relevance = true
    var queryIssue: String?
    let search = WorkspaceSearchSession()
    private(set) var catalogue = CatalogueResult()
    private(set) var folderResultScope: Scope?
    private(set) var indexes = [UUID: LibraryIndex]()
    let database: LibraryDatabase
    var indexStatus: IndexStatus = .working
    @ObservationIgnored private var indexing: Task<Void, Never>?

    init(database: LibraryDatabase) {
        self.database = database
    }

    deinit { indexing?.cancel() }

    func synchronize(_ shelves: [Shelf], reload: Bool) {
        search.cancel()
        let live = Dictionary(shelves.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        indexes = indexes.filter { live[$0.key] != nil }
        for shelf in shelves where reload || indexes[shelf.id]?.matches(shelf.library) != true {
            indexes[shelf.id] = LibraryIndex(shelf.library)
        }
        folderExpansion.prune(shelves: shelves, indexes: indexes)
        if let prior = article {
            if let shelf = live[prior.id.library], shelf.mode == prior.mode, shelf.library.root == prior.library.root,
               let doc = shelf.library.documents.first(where: { $0.id == prior.id.document }) {
                article = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
            } else {
                browsing = true
                current = nil
                focus = false
            }
        }
        // A detached/replaced library or changed access mode must not leave
        // clickable rows from its previous snapshot on screen.
        var seen = Set<UUID>()
        var stale = Set<UUID>()
        for item in catalogue.entries where seen.insert(item.id.library).inserted {
            guard let shelf = live[item.id.library], shelf.mode == item.mode,
                  shelf.library.root == item.library.root, shelf.library.revision == item.library.revision else {
                stale.insert(item.id.library)
                continue
            }
        }
        // In a global list keep other libraries' reader and selection mounted.
        if !stale.isEmpty {
            catalogue.entries.removeAll { stale.contains($0.id.library) }
            catalogue.matches = catalogue.matches.filter { !stale.contains($0.key.library) }
            checked = checked.filter { !stale.contains($0.library) }
            if let library = folderResultScope?.libraryID, stale.contains(library) { folderResultScope = nil }
        }
    }

    func refreshIndex(_ shelves: [Shelf]) {
        indexing?.cancel()
        indexStatus = .working
        // Always index every mount. The selection is only a filter on results.
        indexing = Task { [weak self, database] in
            do {
                try Task.checkCancellation()
                try await database.sync(shelves)
                if !Task.isCancelled { self?.indexStatus = .ready }
            } catch {
                guard !Task.isCancelled else { return }
                Desktop.log.error("Index synchronization failed, using in-memory search")
                self?.indexStatus = .fallback
            }
        }
    }

    private func invalidateResults() {
        search.cancel()
        catalogue = CatalogueResult()
        folderResultScope = nil
        checked.removeAll()
    }

    func restore(_ page: BrowsePage) {
        article = nil
        checked.removeAll()
        scope = page.scope
        surface = page.surface
        recentLibraryID = page.recent
        browsing = page.reader == nil
        focus = page.focus
        filters = page.filters
        if query != page.query { relevance = true }
        query = page.query
        current = page.reader
    }

    func open(_ target: Scope, on next: BrowserSurface, filter: LibraryFilter = .init(), text: String = "") {
        surface = next.accepts(target) ? next : .directory
        checked.removeAll()
        focus = false
        browsing = true
        scope = target
        filters = filter
        if query != text { relevance = true }
        query = text
        current = nil
    }

    func navigate(to key: EntryKey, folder: UUID?) {
        article = nil
        surface = .directory
        scope = .place(key.library, folder)
        browsing = false
        filters = LibraryFilter()
        if !query.isEmpty { relevance = true }
        query = ""
        current = key
    }

    func reject(_ error: Error) {
        invalidateResults()
        current = nil
        focus = false
        browsing = true
        queryIssue = error.localizedDescription
    }

    /// Return true if a reader disappeared. A removed history/inline match
    /// must fall back to the list instead of reading an unrelated first hit.
    func accept(_ result: CatalogueResult, layered: Bool, intent: WorkspaceSearchSession.Intent) -> Bool {
        folderResultScope = layered ? scope : nil
        catalogue = result
        checked.formIntersection(result.entries.map(\.id))
        if layered, let article, !browsing, current == article.id { return false }
        article = nil
        let retained = result.entries.contains { $0.id == intent.preferred }
        let lost = !retained && intent.preferred != nil && !browsing && current == intent.preferred
        if lost && (intent.afterInlineEdit || intent.restoring?.reader != nil) {
            browsing = true
            focus = false
        }
        current = retained ? intent.preferred : result.entries.first?.id
        if current == nil { focus = false }
        return lost
    }
}

extension Workspace {
    // Keep existing bindings and command destinations on the same state as the browser.
    var scope: Scope { selection.scope }
    var current: EntryKey? { selection.current }
    var surface: BrowserSurface { selection.surface }
    var queryIssue: String? { selection.queryIssue }
    var relevance: Bool { selection.relevance }
    var focus: Bool { selection.focus }
    var browsing: Bool { selection.browsing }
    var busySearching: Bool { selection.search.busy }
    var results: [Entry] { selection.catalogue.entries }
    var indexStatus: IndexStatus { selection.indexStatus }
    var indexes: [UUID: LibraryIndex] { selection.indexes }
    var folderScrollMemory: FolderScrollMemory { selection.folderScrollMemory }
    func searchHit(for key: EntryKey) -> SearchHit? {
        if let result = selection.materialResult, result.key == key, current == key, query.isEmpty {
            return result.hit
        }
        return selection.catalogue.matches[key]
    }
    var folderExpansion: FolderExpansionState {
        get { selection.folderExpansion }
        set { selection.folderExpansion = newValue }
    }
    var browseTrail: BrowseTrail {
        get { selection.browseTrail }
        set { selection.browseTrail = newValue }
    }
    var expanded: Set<Scope> {
        get { selection.expanded }
        set { selection.expanded = newValue }
    }
    var checked: Set<EntryKey> {
        get { selection.checked }
        set { selection.checked = newValue }
    }
    var recentLibraryID: UUID? {
        get { selection.recentLibraryID }
        set { selection.recentLibraryID = newValue }
    }
}
