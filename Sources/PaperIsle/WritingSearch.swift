import Foundation
import IsleCore

enum WritingSearch {
    static let maxQuery = Policy.maxQuery
    struct Source<ID: Sendable>: Sendable {
        let id: ID
        let title: String
        let body: String
    }
    typealias Row = Source<UUID>

    static func term(_ query: String) -> String? {
        guard !Task.isCancelled, query.utf8.count <= ReadingPolicy.maxQueryBytes else { return nil }
        let term = query.clean
        guard !term.isEmpty, term.count <= maxQuery,
              term.rangeOfCharacter(from: .controlCharacters) == nil,
              term.rangeOfCharacter(from: .newlines) == nil else { return nil }
        return term
    }

    /// Save the bounded body matches until every higher priority title is seen.
    static func matches<ID>(_ query: String, in rows: [Source<ID>], limit: Int) -> [ID]? {
        guard limit > .zero, let term = term(query) else { return nil }
        var titles = [ID](), bodies = [ID]()
        for row in rows {
            guard !Task.isCancelled else { return nil }
            if row.title.range(of: term, options: .caseInsensitive) != nil {
                titles.append(row.id)
                if titles.count == limit { return titles }
            } else if bodies.count < limit, row.body.range(of: term, options: .caseInsensitive) != nil {
                bodies.append(row.id)
            }
        }
        return titles + bodies.prefix(limit - titles.count)
    }
}

/// Routing never depends on a title, row index or the library hidden behind the editors.
enum WritingTarget: Hashable, Sendable {
    case place(Mount, UUID?)
    case note(Mount, UUID)
    case tab(UUID)
    case draft(UUID)
}

struct WritingNode: Identifiable, Sendable {
    let id: WritingTarget
    let title: String
    let level: Int
    let location: String

    init(_ id: WritingTarget, _ title: String, level: Int = .zero, location: String = "") {
        self.id = id
        self.title = title.clean.isEmpty ? TabPolicy.untitled : title
        self.level = level
        self.location = location
    }
}

struct WritingIndex: Sendable {
    private struct Candidate: Sendable {
        let target: WritingTarget
        let title: String
        let library: UUID
        let folder: UUID?
        let fallback: String

        init(_ target: WritingTarget, _ title: String, _ library: UUID, _ folder: UUID?, fallback: String = "") {
            self.target = target
            self.title = title.clean.isEmpty ? TabPolicy.untitled : title
            self.library = library
            self.folder = folder
            self.fallback = fallback
        }
    }

    private var rows = [WritingSearch.Source<Candidate>]()
    private let shelves: [Shelf]
    private let indexes: [UUID: LibraryIndex]
    private let open: Set<EntryKey>

    // Only freeze live editor values and local drafts on the main actor.
    // Shelves and folder indexes are copy-on-write snapshots.
    @MainActor init(_ model: Workspace) {
        shelves = model.shelves
        indexes = model.indexes
        open = Set(model.editorTabs.map(\.key))
        let sessions = Set(model.editorTabs.map(\.id))
        for tab in model.editorTabs {
            let item = Candidate(.tab(tab.id), tab.tabName, tab.key.library, tab.input.folderID)
            rows.append(.init(id: item, title: item.title, body: tab.input.body))
        }
        for draft in model.drafts?.items ?? [] where !sessions.contains(draft.id) {
            let item = Candidate(.draft(draft.id), draft.title, draft.libraryID, draft.folderID, fallback: draft.libraryName)
            rows.append(.init(id: item, title: item.title, body: draft.body))
        }
    }

    func find(_ query: String) -> [WritingNode]? {
        guard WritingSearch.term(query) != nil else { return nil }
        var candidates = rows
        for shelf in shelves {
            let mount = shelf.mount
            for doc in shelf.library.documents {
                guard !Task.isCancelled else { return nil }
                guard !open.contains(.init(library: shelf.id, document: doc.id)) else { continue }
                let item = Candidate(.note(mount, doc.id), doc.title, shelf.id, doc.folderID)
                candidates.append(.init(id: item, title: doc.title, body: doc.body))
            }
        }
        let names = Dictionary(shelves.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        return WritingSearch.matches(query, in: candidates, limit: QuickOpenPolicy.rowLimit)?.map { item in
            let path = indexes[item.library]?.compactPath(to: item.folder) ?? ""
            let label = [names[item.library] ?? item.fallback, path].filter { !$0.isEmpty }
            return WritingNode(item.target, item.title, location: label.joined(separator: QuickOpenPolicy.breadcrumb))
        }
    }
}

extension Workspace {
    func writingTree(expanded: Set<Scope>) -> [WritingNode] {
        var result = [WritingNode]()
        let open = Set(editorTabs.map(\.key))
        let byLibrary = Dictionary(grouping: editorTabs, by: { $0.key.library })
        for shelf in shelves {
            let mount = shelf.mount
            result.append(.init(.place(mount, nil), shelf.displayName))
            guard expanded.contains(.library(shelf.id)), let index = indexes[shelf.id] else { continue }
            let tabs = Dictionary(grouping: byLibrary[shelf.id] ?? [], by: { $0.input.folderID })
            func notes(_ folder: UUID?, _ level: Int) {
                for tab in tabs[folder] ?? [] {
                    result.append(.init(.tab(tab.id), tab.tabName, level: level))
                }
                let docs = shelf.library.documents
                let positions = folder.map { index.directPositions[$0] ?? [] } ?? docs.indices.filter { docs[$0].folderID == nil }
                for position in positions where docs.indices.contains(position) {
                    let doc = docs[position]
                    guard !open.contains(.init(library: shelf.id, document: doc.id)) else { continue }
                    result.append(.init(.note(mount, doc.id), doc.title, level: level))
                }
            }
            notes(nil, 1)
            for line in index.visible(in: shelf.id, expanded: expanded) {
                result.append(.init(.place(mount, line.id), line.folder.name, level: line.level))
                if expanded.contains(.folder(shelf.id, line.id)) { notes(line.id, line.level + 1) }
            }
        }
        return result
    }

    func openWritingTarget(_ target: WritingTarget) {
        guard panel == nil, canSwitchEditor, activeEditorID != nil else { return }
        editors.directoryPopover = false
        switch target {
        case let .place(mount, folder):
            guard let shelf = writable.first(where: { $0.mount == mount }),
                  folder.map({ indexes[mount.id]?.byID[$0] != nil }) != false else {
                notify(CommandDestination.unavailable)
                return
            }
            newDocument(at: .init(shelf: shelf, folderID: folder, tags: []), files: [])
        case let .note(mount, id):
            guard let shelf = shelves.first(where: { $0.mount == mount }),
                  let doc = shelf.library.documents.first(where: { $0.id == id }) else {
                notify(FolderBrowsePolicy.staleArticle)
                return
            }
            openVerifiedArticle(Entry(library: shelf.library, mode: shelf.mode, doc: doc), opening: .foreground)
        case let .tab(id):
            activateEditor(id)
        case let .draft(id):
            guard let draft = drafts?.items.first(where: { $0.id == id }) else {
                notify(DraftPolicy.stale.message)
                return
            }
            let key = EntryKey(library: draft.libraryID, document: draft.documentID)
            guard !editors.draftWrites.busy, editor(for: key) == nil,
                  let shelf = writable.first(where: { $0.id == draft.libraryID }),
                  let doc = draft.original(in: shelf.library) else {
                panel = .drafts(draft.existing ? key : nil)
                return
            }
            openEditor(shelf.library, doc, [], recovered: draft)
        }
    }
}
