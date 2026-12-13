import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct LibraryBrowserTests {
    private let parent: LibraryFolder
    private let child: LibraryFolder
    private let other: LibraryFolder
    private let rootNote: Document
    private let guide: Document
    private let report: Document
    private let draft: Document
    private let shelf: Shelf

    init() {
        let parent = LibraryFolder(name: "Team 2")
        let child = LibraryFolder(name: "设计", parentID: parent.id)
        let other = LibraryFolder(name: "Team 10")
        let markdown = Source(name: "手册.md", digest: "markdown", segments: [
            Segment(locator: "第 1 行", text: "部署流程")
        ])
        let pdf = Source(name: "预算.PDF", digest: "pdf", segments: [
            Segment(locator: "第 2 页", text: "季度成本")
        ])
        let rootNote = Document(title: "Doc 10", body: "总览", modified: Date(timeIntervalSince1970: 20))
        let guide = Document(title: "Doc 2", body: "指南", modified: Date(timeIntervalSince1970: 10),
                             sources: [markdown], folderID: parent.id, tags: ["API", "Beta"])
        let report = Document(title: "Doc 11", body: "报告", modified: Date(timeIntervalSince1970: 30),
                              sources: [markdown, pdf], folderID: child.id, tags: ["api", "Alpha"])
        let draft = Document(title: "Doc 1", body: "草案", modified: Date(timeIntervalSince1970: 40),
                             sources: [pdf], folderID: other.id, tags: ["Cloud"])
        self.parent = parent
        self.child = child
        self.other = other
        self.rootNote = rootNote
        self.guide = guide
        self.report = report
        self.draft = draft
        let library = Library(id: UUID(), name: "个人", revision: UUID(),
                              root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                              documents: [rootNote, guide, report, draft], folders: [other, child, parent])
        shelf = Shelf(library: library, mode: .local)
    }

    // A shared copy can retain all document and folder identifiers.
    private func sharedCopy(mode: AccessMode = .readOnly) -> Shelf {
        let source = shelf.library
        let copy = Library(id: UUID(), name: "共享", revision: source.revision,
                           root: source.root.deletingLastPathComponent().appending(path: UUID().uuidString),
                           documents: source.documents, folders: source.folders)
        return Shelf(library: copy, mode: mode)
    }

    private func ids(in scope: Scope = .all, filter: LibraryFilter = .init(),
                     query: String = "", order: LibraryOrder? = nil) -> [UUID] {
        Catalogue.entries(shelves: [shelf], state: LocalState(order: order), scope: scope,
                          query: query, filter: filter).map(\.doc.id)
    }

    @Test func browserIndexCountsSubtreesAndUniqueSources() {
        let index = LibraryIndex(shelf.library)
        #expect(index.totals == 4)
        #expect(index.sourceCount == 2)
        #expect(index.counts == [parent.id: 2, child.id: 1, other.id: 1])
        #expect(index.path(to: child.id) == [parent, child])
        #expect(index.path(to: nil).isEmpty)
        #expect(index.path(to: UUID()).isEmpty)
        #expect(index.tags.map(\.name) == ["API", "Alpha", "Beta", "Cloud"])
        #expect(index.tags.map(\.count) == [2, 1, 1, 1])
        let merged = LibraryIndex.combineTags([index.tags, LibraryIndex(sharedCopy().library).tags])
        #expect(merged.map(\.id) == index.tags.map(\.id))
        #expect(merged.map(\.count) == [4, 2, 2, 2])
    }

    @Test func expandedBranchesAreScopedByLibrary() {
        let index = LibraryIndex(shelf.library)
        let library = Scope.place(shelf.id, nil)
        #expect(library == .library(shelf.id))
        #expect(index.visible(in: shelf.id, expanded: []).isEmpty)
        let closed = index.visible(in: shelf.id, expanded: [library, .folder(sharedCopy().id, parent.id)])
        #expect(closed.map(\.id) == [parent.id, other.id])
        let open = index.visible(in: shelf.id, expanded: [library, .place(shelf.id, parent.id)])
        #expect(open.map(\.id) == [parent.id, child.id, other.id])
        #expect(open.map(\.level) == [1, 2, 1])
        #expect(open.map(\.count) == [2, 1, 1])
        #expect(open.map(\.hasChildren) == [true, false, false])
    }

    @Test func scopeAndFavoritesUseCompoundKeys() {
        let copy = sharedCopy()
        let personal = EntryKey(library: shelf.id, document: report.id)
        let shared = EntryKey(library: copy.id, document: report.id)
        let saved = LocalState(favorites: [shared])
        func keys(_ scope: Scope, recursive: Bool = true) -> [EntryKey] {
            Catalogue.entries(shelves: [copy, shelf], state: saved, scope: scope, query: "报告",
                              filter: LibraryFilter(recursive: recursive)).map(\.id)
        }
        let expected = [personal, shared].sorted { $0.library.uuidString < $1.library.uuidString }
        #expect(keys(.all) == expected)
        #expect(keys(.all, recursive: false) == expected)
        #expect(keys(.saved, recursive: false) == [shared])
        #expect(keys(.folder(shelf.id, parent.id)) == [personal])
        #expect(keys(.folder(copy.id, parent.id)) == [shared])
        #expect(keys(.library(copy.id)) == [shared])
        #expect(keys(.library(UUID())).isEmpty)
        #expect(keys(.folder(shelf.id, UUID())).isEmpty)
    }

    @Test func recursiveScopeAndTagsIntersectWithSearch() {
        let branch = Scope.folder(shelf.id, parent.id)
        let direct = LibraryFilter(recursive: false)
        #expect(!direct.isRestricted)
        #expect(ids(in: .library(shelf.id), filter: direct) == [rootNote.id])
        #expect(ids(in: branch, filter: direct) == [guide.id])
        #expect(ids(in: branch) == [report.id, guide.id])
        #expect(ids(in: branch, query: " 部署流程 ") == [report.id, guide.id])
        #expect(ids(query: "aPi") == [report.id, guide.id])
        let filter = LibraryFilter(kind: .pdf, tag: " Api ")
        #expect(filter.isRestricted)
        #expect(ids(in: branch, filter: filter, query: "季度成本") == [report.id])
        #expect(ids(filter: filter, query: "草案").isEmpty)
        #expect(ids(filter: LibraryFilter(tag: "AP")).isEmpty)
        #expect(ids(query: "季\n度").isEmpty)
        #expect(ids(query: String(repeating: "字", count: Policy.maxQuery + 1)).isEmpty)
    }

    @Test func kindFiltersDistinguishNotesAndAttachments() {
        #expect(ids(filter: .init(kind: .note)) == [rootNote.id])
        #expect(ids(filter: .init(kind: .topic)) == [draft.id, report.id, guide.id])
        #expect(ids(filter: .init(kind: .pdf)) == [draft.id, report.id])
        #expect(ids(filter: .init(kind: .root)) == [rootNote.id])
        #expect(ids(filter: .init(kind: .untagged)) == [rootNote.id])
        var note = rootNote
        note.folderID = child.id
        #expect(LibraryFilter(kind: .untagged).includes(note))
        #expect(!LibraryFilter(kind: .root).includes(note))
        note.sources = [Source(name: "旧版.pdf.txt", digest: "text", segments: [])]
        #expect(!LibraryFilter(kind: .pdf).includes(note))
    }

    @Test func sortsBySelectedOrderAndKeepsExamplesLast() {
        let latest = [draft.id, report.id, rootNote.id, guide.id]
        #expect(ids() == latest)
        #expect(ids(order: .latest) == latest)
        #expect(ids(order: .oldest) == Array(latest.reversed()))
        #expect(ids(order: .title) == [draft.id, guide.id, rootNote.id, report.id])
        #expect(ids(order: .sources) == [report.id, draft.id, guide.id, rootNote.id])
        let example = sharedCopy(mode: .example)
        for order in LibraryOrder.allCases {
            let entries = Catalogue.entries(shelves: [example, shelf], state: LocalState(order: order),
                                            scope: .all, query: "")
            let expected = [shelf, example].flatMap { item in
                ids(order: order).map { EntryKey(library: item.id, document: $0) }
            }
            #expect(entries.map(\.id) == expected)
        }
    }

    @Test func legacyDuplicateManualRanksStayStableAcrossEditsAndRenames() {
        let source = shelf.library
        var a = rootNote, b = guide
        b.folderID = a.folderID
        a.position = .zero
        b.position = a.position
        func documentOrder(_ docs: [Document], by order: LibraryOrder) -> [UUID] {
            docs.map { Entry(library: source, mode: .local, doc: $0) }.sorted(by: order.precedes).map(\.doc.id)
        }
        let manual = documentOrder([a, b], by: .manual)
        let latest = documentOrder([a, b], by: .latest)
        swap(&a.modified, &b.modified)
        #expect(documentOrder([b, a], by: .manual) == manual)
        #expect(documentOrder([b, a], by: .latest) == Array(latest.reversed()))

        var left = parent, right = other
        left.profile = FolderProfile(order: .zero)
        right.profile = left.profile
        func folderOrder(_ rows: [LibraryFolder]) -> [UUID] {
            let library = Library(id: source.id, name: source.name, revision: source.revision,
                                  root: source.root, documents: [], folders: rows)
            return LibraryIndex(library).branches[nil]?.map(\.id) ?? []
        }
        let original = folderOrder([left, right])
        swap(&left.name, &right.name)
        #expect(folderOrder([right, left]) == original)
        left.profile = nil
        right.profile = nil
        #expect(folderOrder([left, right]) == [right.id, left.id])
    }

    @Test func transferRoundTripPreservesSelectionAndDestination() throws {
        let selection: Set<UUID> = [guide.id, report.id]
        let original = DocumentTransfer(libraryID: shelf.id, revision: shelf.library.revision, ids: selection)
        let payload = try JSONDecoder().decode(DocumentTransfer.self, from: JSONEncoder().encode(original))
        for mode in [AccessMode.local, .editor] {
            for destination: UUID? in [other.id, nil] {
                let target = Shelf(library: shelf.library, mode: mode)
                let change = try payload.change(in: target, folder: destination)
                guard case .moveDocuments(let ids, let folder) = change else {
                    Issue.record("拖放应生成移动文档操作")
                    return
                }
                #expect(ids == selection)
                #expect(folder == destination)
            }
        }
    }

    @Test func rejectsStaleCrossLibraryReadOnlyAndInvalidTransfers() {
        func payload(_ ids: Set<UUID>, revision: UUID? = nil) -> DocumentTransfer {
            DocumentTransfer(libraryID: shelf.id, revision: revision ?? shelf.library.revision, ids: ids)
        }
        let valid = payload([rootNote.id])
        for mode in [AccessMode.readOnly, .example] {
            let target = Shelf(library: shelf.library, mode: mode)
            #expect(throws: Problem.self) { try valid.change(in: target, folder: parent.id) }
        }
        #expect(throws: Problem.self) { try valid.change(in: sharedCopy(mode: .editor), folder: parent.id) }
        #expect(throws: Problem.self) { try valid.change(in: shelf, folder: UUID()) }
        #expect(throws: Problem.self) { try payload([rootNote.id], revision: UUID()).change(in: shelf, folder: parent.id) }
        #expect(throws: Problem.self) { try payload([]).change(in: shelf, folder: parent.id) }
        #expect(throws: Problem.self) { try payload([rootNote.id, UUID()]).change(in: shelf, folder: parent.id) }
    }

    @Test func legacyStateRetainsFavoritesAndCanPersistBrowserOptions() throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = temporary.appending(path: "legacy.json")
        let old = """
        {"mounts":[],"favorites":[{"library":"\(shelf.id)","document":"\(guide.id)"}],
         "examples":false,"serif":true,"size":18}
        """
        try Data(old.utf8).write(to: file)
        var state = try LocalState.read(from: file)
        #expect(state.order == nil && state.lastBrowse == nil)
        #expect(!state.examples && state.serif && state.size == .large)
        let saved = Catalogue.entries(shelves: [shelf], state: state, scope: .saved, query: "")
        #expect(saved.map(\.doc.id) == [guide.id])
        state.lastBrowse = .folder(shelf.id, parent.id)
        state.order = .oldest
        try state.save(to: file)
        let loaded = try LocalState.read(from: file)
        let scope = try #require(loaded.lastBrowse)
        #expect(loaded.favorites == state.favorites)
        #expect(scope == .folder(shelf.id, parent.id))
        #expect(loaded.order == .oldest)
        let entries = Catalogue.entries(shelves: [shelf], state: loaded, scope: scope, query: "")
        #expect(entries.map(\.doc.id) == [guide.id, report.id])
    }
}
