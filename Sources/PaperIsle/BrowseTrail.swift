import SwiftUI
import IsleCore
import OSLog

enum TrailDirection {
    case back, forward
    var title: String { self == .back ? "后退" : "前进" }
    var icon: String { self == .back ? "arrow.backward" : "arrow.forward" }
    var key: KeyEquivalent { self == .back ? "[" : "]" }
    var step: Int { self == .back ? TabPolicy.previous : TabPolicy.next }
}

/// Only identifiers and search state live in the navigation stack. Text
/// anchors stay in ReadingHistory, draft positions in the editor sessions.
struct BrowsePage: Equatable {
    let scope: Scope
    let surface: BrowserSurface
    let query: String
    let filters: LibraryFilter
    let recent: UUID?
    let reader: EntryKey?
    let root: URL?
    let access: AccessMode?
    let focus: Bool

    var libraryID: UUID? { reader?.library ?? scope.libraryID ?? recent }

    func valid(shelves: [Shelf], indexes: [UUID: LibraryIndex], rules: [SmartRule]) -> Bool {
        guard surface.accepts(scope), query.count <= Policy.maxQuery, query.utf8.count <= ReadingPolicy.maxQueryBytes else { return false }
        if case let .smart(id) = scope, !rules.contains(where: { $0.id == id }) { return false }
        if let id = scope.libraryID, indexes[id] == nil { return false }
        if case let .folder(id, folder) = scope, indexes[id]?.byID[folder] == nil { return false }
        if let recent, indexes[recent] == nil { return false }
        guard let libraryID else { return root == nil && access == nil }
        guard let shelf = shelves.first(where: { $0.id == libraryID }),
              root == shelf.library.root, root?.isFileURL == true, access == shelf.mode else { return false }
        return reader.map { key in shelf.library.documents.contains { $0.id == key.document } } ?? true
    }

    func replaces(_ prior: Self) -> Bool {
        scope == prior.scope && surface == prior.surface && reader == prior.reader && recent == prior.recent &&
        root == prior.root && access == prior.access && query.clean.isEmpty == prior.query.clean.isEmpty
    }
}

enum BrowseStop: Equatable {
    case tab(UUID)
    case page(BrowsePage)
}

struct BrowseTrail {
    static let capacity = 128
    private(set) var stops: [BrowseStop] = []
    private(set) var index: Int?
    var current: BrowseStop? { index.map { stops[$0] } }

    /// Replace the expired reader in place so a failed restore cannot erase
    /// the forward path. A newer navigation always wins.
    mutating func recover(_ page: BrowsePage, with fallback: BrowseStop) {
        guard let index, current == .page(page), page.reader != nil,
              case let .page(list) = fallback, list.reader == nil, list.scope == page.scope,
              list.surface == page.surface, list.query == page.query, list.filters == page.filters,
              list.recent == page.recent else { return }
        stops[index] = fallback
    }

    mutating func record(_ next: BrowseStop) {
        guard next != current else { return }
        if let index {
            stops.removeSubrange(stops.index(after: index)...)
            if case let .page(last) = stops[index], case let .page(page) = next, page.replaces(last) {
                stops[index] = next
                return
            }
        }
        stops.append(next)
        if stops.count > Self.capacity { stops.removeFirst() }
        index = stops.indices.last
    }

    func destination(_ direction: TrailDirection, available: (BrowseStop) -> Bool) -> Int? {
        guard var slot = index else { return nil }
        slot += direction.step
        while stops.indices.contains(slot) {
            if stops[slot] != current && available(stops[slot]) { return slot }
            slot += direction.step
        }
        return nil
    }

    mutating func move(_ direction: TrailDirection, available: (BrowseStop) -> Bool) -> BrowseStop? {
        guard let next = destination(direction, available: available) else { return nil }
        index = next
        return stops[next]
    }
}

extension Workspace {
    var trailStop: BrowseStop? {
        guard started, !inProgress, !shelves.isEmpty else { return nil }
        if let activeEditorID, libraryEditor == nil { return .tab(activeEditorID) }
        guard !busySearching, queryIssue == nil, query.count <= Policy.maxQuery,
              query.utf8.count <= ReadingPolicy.maxQueryBytes, browsing || current != nil else { return nil }
        let reader = browsing ? nil : current
        let recent = surface == .recent ? recentLibraryID : nil
        let book = shelves.first { $0.id == (reader?.library ?? scope.libraryID ?? recent) }
        return .page(BrowsePage(scope: scope, surface: surface, query: query, filters: filters, recent: recent,
                                reader: reader, root: book?.library.root, access: book?.mode, focus: focus))
    }

    private func available(_ stop: BrowseStop) -> Bool {
        switch stop {
        case let .page(page): return page.valid(shelves: shelves, indexes: indexes, rules: local.rules ?? [])
        case let .tab(id):
            guard let tab = editorTabs.first(where: { $0.id == id }), !tab.closing else { return false }
            if let reading = tab.reading { return reading.resolve(in: shelves) != nil }
            return writable.contains { tab.acceptsCommandTarget($0.library) }
        }
    }

    func canTravel(_ direction: TrailDirection) -> Bool {
        libraryEditor == nil && panel == nil && !inProgress && !leavingEditors && closingEditor == nil &&
        browseTrail.destination(direction, available: available) != nil
    }

    func travel(_ direction: TrailDirection) {
        guard libraryEditor == nil, panel == nil, canSwitchEditor else { return }
        var next = browseTrail
        guard let stop = next.move(direction, available: available) else { return }
        browseTrail = next
        switch stop {
        case let .tab(id): activateEditor(id)
        case let .page(page): restoreBrowser(page)
        }
        Desktop.log.info("Restored browsing stop, back: \(direction == .back, privacy: .public)")
    }
}

struct BrowseTrailButtons: View {
    @ObservedObject var model: Workspace
    var inToolbar = false
    var body: some View {
        button(.back)
        button(.forward)
    }

    private func button(_ direction: TrailDirection) -> some View {
        Button { model.travel(direction) } label: {
            let label = Label(direction.title, systemImage: direction.icon)
            if inToolbar { label.labelStyle(.iconOnly).navigationTarget() }
            else { label }
        }
        .disabled(!model.canTravel(direction)).help(direction.title)
    }
}
