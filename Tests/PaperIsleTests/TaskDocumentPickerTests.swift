import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct TaskDocumentPickerTests {
    private enum Sample {
        static let library = "阅读"
        static let title = "使用手册"
        static let folder = "笔记"
        static let child = "文摘"
        static let tag = "Desk"
        static let body = "不参与匹配的正文"
        static let another = "副本"
        static let combined = "\(library)/\(folder)/\(child) 手册 #desk"
    }

    private func shelf(_ documents: [Document], folders: [LibraryFolder] = [], id: UUID = UUID(),
                       revision: UUID = UUID(), path: String = Sample.library, mode: AccessMode = .local) -> Shelf {
        let root = URL.temporaryDirectory.appending(path: path)
        return Shelf(library: Library(id: id, name: Sample.library, revision: revision, root: root,
                                      documents: documents, folders: folders), mode: mode)
    }

    private func snapshot(_ shelves: [Shelf], state: LocalState = .init()) -> TaskDocumentSnapshot {
        let indexes = Dictionary(uniqueKeysWithValues: shelves.map { ($0.id, LibraryIndex($0.library)) })
        return TaskDocumentSnapshot(version: UUID(), shelves: shelves, state: state, indexes: indexes)
    }

    @Test func sameTitleAndDocumentIDAcrossLibrariesRemainDistinctAndResolveToExactMount() throws {
        let parent = LibraryFolder(name: Sample.folder)
        let child = LibraryFolder(name: Sample.child, parentID: parent.id)
        let doc = Document(title: Sample.title, body: Sample.body, folderID: child.id, tags: [Sample.tag])
        let shelves = [AccessMode.readOnly, .local].map { shelf([doc], folders: [parent, child], mode: $0) }
        let source = snapshot(shelves)
        let page = try source.search(Sample.combined)
        #expect(page.total == shelves.count)
        #expect(Set(page.rows.compactMap(\.disambiguation)).count == shelves.count)
        for row in page.rows {
            let entry = try source.resolve(row.id, in: shelves.reversed())
            #expect(entry.id.library == row.id.libraryID && entry.id.document == doc.id)
            #expect(row.tag == Sample.tag && row.location.contains(Sample.child))
        }
        #expect(try source.search(Sample.body).rows.isEmpty)
    }

    @Test func folderMatchesCannotCrowdDocumentsOutOfTheShortlist() throws {
        let folders = (0...QuickOpenPolicy.rowLimit).map { LibraryFolder(name: Sample.folder + String($0)) }
        let doc = Document(title: Sample.title, body: "", folderID: folders.last?.id)
        let library = shelf([doc], folders: folders)
        let source = snapshot([library])
        let page = try source.search(Sample.folder)
        let target = QuickOpenTarget.document(EntryKey(library: library.id, document: doc.id))
        #expect(page.total == 1 && page.rows.map(\.id) == [target])
        let unfiltered = try QuickOpenSearch.run(Sample.folder, shelves: [library], state: LocalState())
        #expect(unfiltered.total == folders.count + 1 && unfiltered.rows.count == QuickOpenPolicy.rowLimit)
    }

    @Test func emptyQueryPrefersVisitedDocumentsOverPinnedFoldersAndKeepsOriginalTotal() throws {
        let folder = LibraryFolder(name: Sample.folder)
        let pinned = Document(title: Sample.title, body: "", modified: .distantPast)
        let docs = (0..<QuickOpenPolicy.rowLimit).map { Document(title: String($0), body: "") }
        let library = shelf(docs + [pinned], folders: [folder])
        let key = EntryKey(library: library.id, document: pinned.id)
        let state = LocalState(visits: [RecentVisit(key: key, date: .now, count: 1)],
                               pinned: [.folder(library.id, folder.id)])
        let page = try snapshot([library], state: state).search("")
        #expect(page.total == docs.count + 1 && page.rows.count == QuickOpenPolicy.rowLimit)
        #expect(page.rows.first?.id == .document(key) && page.rows.first?.recent == true)
    }

    @Test func revisionUnmountRemovalAndWrongTargetFailClosed() throws {
        let doc = Document(title: Sample.title, body: "")
        let original = shelf([doc])
        let source = snapshot([original])
        let target = try #require(source.search("").rows.first?.id)
        let replaced = shelf([doc], id: original.id)
        let moved = shelf([doc], id: original.id, revision: original.library.revision, path: Sample.another)
        let removed = shelf([], id: original.id, revision: original.library.revision)
        for current in [[], [replaced], [moved], [removed], [shelf([doc])]] {
            #expect(throws: Problem.self) { try source.resolve(target, in: current) }
        }
        #expect(throws: Problem.self) { try source.resolve(.library(original.id), in: [original]) }
        #expect(throws: Problem.self) { try source.resolve(.folder(original.id, doc.id), in: [original]) }
    }

    @Test func invalidQueriesNeverFallBackToRecentDocuments() throws {
        let source = snapshot([shelf([Document(title: Sample.title, body: "")])])
        for input in ["#", "a\n", "a//b", String(repeating: "a", count: Policy.maxQuery + 1)] {
            #expect(throws: Problem.self) { try source.search(input) }
        }
        #expect(try snapshot([]).search("").total == .zero)
    }
}
