import Foundation
import IsleCore

/// A search can include descendants; the folder page must never borrow its
/// selection. Retain identifiers only, scoped to the currently mounted page.
struct FolderBatchSelection {
    struct Page: Equatable {
        let scope: Scope
        let mode: AccessMode
        private let root: URL
        private let revision: UUID

        init?(shelf: Shelf, index: LibraryIndex, scope: Scope) {
            guard shelf.id == scope.libraryID, shelf.library.root.isFileURL, index.matches(shelf.library),
                  scope.folderID.map({ index.byID[$0] != nil }) ?? true else { return nil }
            self.scope = scope
            mode = shelf.mode
            root = shelf.library.root
            revision = shelf.library.revision
        }

        func accepts(_ entry: Entry) -> Bool {
            entry.library.id == scope.libraryID && entry.mode == mode &&
                entry.library.root == root && entry.library.revision == revision
        }
    }

    enum Action {
        case move, addTags, removeTags, share

        var editsLibrary: Bool { self != .share }
    }

    let page: Page
    private(set) var preview: FolderPreview?
    private(set) var ids = Set<UUID>()
    private var previewIDs = Set<UUID>()
    private var anchor: UUID?

    init(page: Page, preview: FolderPreview?) {
        self.page = page
        self.preview = preview
    }

    /// No selections hidden by a disclosure change may enter a batch action.
    mutating func changePreview(_ next: FolderPreview?) {
        guard next != preview else { return }
        ids.subtract(previewIDs)
        previewIDs.removeAll()
        anchor = nil
        preview = next
    }

    private func accepts(_ entry: Entry, from source: FolderPreview?) -> Bool {
        guard page.accepts(entry) else { return false }
        if let source {
            return preview == source && source.parent == page.scope && entry.doc.folderID == source.folderID
        }
        return entry.doc.folderID == page.scope.folderID
    }

    mutating func toggle(_ entry: Entry, from source: FolderPreview?, extending: Bool,
                         direct: [Entry], expanded: [Entry]) -> Bool {
        guard accepts(entry, from: source) else { return false }
        let id = entry.doc.id
        if extending, let anchor {
            // Expanded articles precede the parent articles in both layouts.
            let rows = expanded + direct
            guard let start = rows.firstIndex(where: { $0.doc.id == anchor }),
                  let end = rows.firstIndex(where: { $0.doc.id == id }) else { return false }
            let range = min(start, end)...max(start, end)
            guard range.allSatisfy({ accepts(rows[$0], from: $0 < expanded.count ? preview : nil) }) else { return false }
            let added = ids.union(rows[range].map(\.doc.id))
            guard added.count <= Policy.maxTopics else { return false }
            ids = added
            previewIDs.formUnion(range.filter { $0 < expanded.count }.map { rows[$0].doc.id })
        } else if ids.contains(id) {
            ids.remove(id)
            previewIDs.remove(id)
        } else {
            guard ids.count < Policy.maxTopics else { return false }
            ids.insert(id)
            if source != nil { previewIDs.insert(id) }
        }
        anchor = id
        return true
    }

    mutating func toggleAll(direct: [Entry], expanded: [Entry]) -> Bool {
        let count = direct.count + expanded.count
        guard count > .zero, count <= Policy.maxTopics,
              expanded.isEmpty || preview != nil,
              direct.allSatisfy({ accepts($0, from: nil) }),
              expanded.allSatisfy({ accepts($0, from: preview) }) else { return false }
        let children = Set(expanded.map(\.doc.id))
        let all = children.union(direct.map(\.doc.id))
        guard all.count == count else { return false }
        anchor = nil
        if ids == all {
            ids.removeAll()
            previewIDs.removeAll()
        } else {
            ids = all
            previewIDs = children
        }
        return true
    }

    /// Recheck the actual source positions before handing the selection to the
    /// existing organization or export sheet. Never operate on a partial set.
    func permits(_ action: Action, in shelf: Shelf, index: LibraryIndex, scope: Scope,
                 preview live: FolderPreview?) -> Bool {
        guard !ids.isEmpty, ids.count <= Policy.maxTopics,
              !action.editsLibrary || shelf.mode.writable,
              Page(shelf: shelf, index: index, scope: scope) == page, live == preview else { return false }
        if let live {
            guard live.parent == scope, let child = index.byID[live.folderID],
                  child.parentID == scope.folderID else { return false }
        }
        var found = Set<UUID>()
        for doc in shelf.library.documents where ids.contains(doc.id) {
            let expected = previewIDs.contains(doc.id) ? live?.folderID : scope.folderID
            guard doc.folderID == expected, found.insert(doc.id).inserted else { return false }
        }
        return found == ids
    }

    /// Dragging an unselected article keeps the existing single-document action.
    /// The drop destination rechecks the transfer's library and revision.
    func dragIDs(for entry: Entry, from source: FolderPreview?) -> Set<UUID> {
        guard page.mode.writable, accepts(entry, from: source) else { return [] }
        return ids.contains(entry.doc.id) ? ids : [entry.doc.id]
    }
}
