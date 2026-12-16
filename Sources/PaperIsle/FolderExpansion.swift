import Foundation
import IsleCore
import OSLog

/// The browsing scope remains the parent. A disclosure is a temporary reference
/// to exactly one child, independent of the sidebar tree and search results.
struct FolderExpansionState {
    static let capacity = 64
    private struct Selection {
        let parent: Scope
        let child: UUID
        let root: URL
        let mode: AccessMode
        let token = UUID()

        func valid(in shelf: Shelf, index: LibraryIndex) -> Bool {
            guard parent.libraryID == shelf.id, root == shelf.library.root, mode == shelf.mode,
                  index.matches(shelf.library), let folder = index.byID[child],
                  folder.parentID == parent.folderID, child != parent.folderID else { return false }
            return parent.folderID.map { index.byID[$0] != nil } ?? true
        }
    }
    private var selections = [Selection]()

    @discardableResult
    mutating func toggle(_ folderID: UUID, in scope: Scope, shelf: Shelf, index: LibraryIndex) -> Bool {
        let next = Selection(parent: scope, child: folderID, root: shelf.library.root, mode: shelf.mode)
        guard next.valid(in: shelf, index: index) else { return false }
        let close = expanded(in: scope, shelf: shelf, index: index) == folderID
        selections.removeAll { $0.parent == scope }
        if !close { selections.insert(next, at: selections.startIndex) }
        if selections.count > Self.capacity { selections.removeLast() }
        return true
    }

    mutating func prune(shelves: [Shelf], indexes: [UUID: LibraryIndex]) {
        selections.removeAll { selection in
            guard let shelf = shelves.first(where: { $0.id == selection.parent.libraryID }),
                  let index = indexes[shelf.id] else { return true }
            return !selection.valid(in: shelf, index: index)
        }
    }

    private func selection(in scope: Scope, shelf: Shelf, index: LibraryIndex) -> Selection? {
        guard let item = selections.first(where: { $0.parent == scope }),
              item.valid(in: shelf, index: index) else { return nil }
        return item
    }

    func expanded(in scope: Scope, shelf: Shelf, index: LibraryIndex) -> UUID? {
        selection(in: scope, shelf: shelf, index: index)?.child
    }

    func preview(in scope: Scope, shelf: Shelf, index: LibraryIndex, order: LibraryOrder) -> FolderPreview? {
        guard let item = selection(in: scope, shelf: shelf, index: index) else { return nil }
        return FolderPreview(parent: scope, folderID: item.child, token: item.token, root: item.root,
                             mode: item.mode, revision: shelf.library.revision, order: order)
    }
}

struct FolderPreview: Equatable, Sendable {
    let parent: Scope
    let folderID: UUID
    fileprivate let token: UUID
    fileprivate let root: URL
    fileprivate let mode: AccessMode
    fileprivate let revision: UUID
    fileprivate let order: LibraryOrder

    func articles(in shelf: Shelf, index: LibraryIndex) -> [Entry] {
        guard parent.libraryID == shelf.id, shelf.library.root == root, shelf.mode == mode,
              shelf.library.revision == revision, index.matches(shelf.library),
              let folder = index.byID[folderID], folder.parentID == parent.folderID,
              let offsets = index.directPositions[folderID] else { return [] }
        var articles = [Entry]()
        articles.reserveCapacity(offsets.count)
        for offset in offsets {
            guard !Task.isCancelled, shelf.library.documents.indices.contains(offset) else { return [] }
            let document = shelf.library.documents[offset]
            guard document.folderID == folderID else { return [] }
            articles.append(Entry(library: shelf.library, mode: mode, doc: document))
        }
        return articles.sorted(by: order.precedes)
    }

    func creation(in shelf: Shelf, index: LibraryIndex, scope: Scope,
                  state: FolderExpansionState) -> CommandDestination.Creation? {
        guard shelf.mode.writable, root.isFileURL,
              self == state.preview(in: scope, shelf: shelf, index: index, order: order) else { return nil }
        return CommandDestination.Creation(shelf: shelf, folderID: folderID, tags: [])
    }

    func current(_ entry: Entry, in shelf: Shelf, index: LibraryIndex, scope: Scope,
                 state: FolderExpansionState) -> Entry? {
        guard self == state.preview(in: scope, shelf: shelf, index: index, order: order) else { return nil }
        return FolderBrowsePolicy.current(entry, in: shelf, scope: .folder(shelf.id, folderID))
    }
}

extension Workspace {
    var folderPreview: FolderPreview? {
        guard showingHome, let shelf = scopedShelf, let index = scopedIndex,
              let id = folderExpansion.expanded(in: scope, shelf: shelf, index: index) else { return nil }
        return folderExpansion.preview(in: scope, shelf: shelf, index: index,
                                       order: folderOrder(in: .folder(shelf.id, id)))
    }

    func toggleFolderPreview(_ folderID: UUID, in parent: Scope, shelf: Shelf) {
        guard showingHome, browsing, activeEditorID == nil, panel == nil, !inProgress, scope == parent,
              let live = scopedShelf, let index = scopedIndex, live.mode == shelf.mode,
              index.matches(shelf.library), folderExpansion.toggle(folderID, in: parent, shelf: live, index: index) else {
            Desktop.log.warning("Ignored outdated folder disclosure")
            notify(FolderBrowsePolicy.unavailable)
            return
        }
        Desktop.log.info("Changed inline folder preview, expanded: \(self.folderPreview != nil, privacy: .public)")
    }

    /// Explicit placement never falls back to the parent or a personal library.
    func newDocument(in preview: FolderPreview) {
        guard canSwitchEditor, panel == nil, browsing, showingHome, activeEditorID == nil,
              folderPreview == preview, let shelf = scopedShelf, let index = scopedIndex,
              let target = preview.creation(in: shelf, index: index, scope: scope, state: folderExpansion) else {
            Desktop.log.warning("Rejected outdated inline note destination")
            notify(FolderBrowsePolicy.unavailable)
            return
        }
        Desktop.log.info("Creating note in expanded folder")
        newDocument(at: target, files: [])
    }

    func folderArticle(_ entry: Entry, preview: FolderPreview?) -> Entry? {
        guard let shelf = scopedShelf else { return nil }
        guard let preview else { return FolderBrowsePolicy.current(entry, in: shelf, scope: scope) }
        guard preview == folderPreview, let index = scopedIndex else { return nil }
        return preview.current(entry, in: shelf, index: index, scope: scope, state: folderExpansion)
    }
}
