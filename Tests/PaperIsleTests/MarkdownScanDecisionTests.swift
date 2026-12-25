import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("MarkdownScanDecision")
struct MarkdownScanDecisionTests {
    private enum Fixture {
        static let libA = UUID()
        static let libB = UUID()
        static let rev1 = UUID()
        static let rev2 = UUID()
        static let rev3 = UUID()
        static let doc1 = UUID()
        static let doc2 = UUID()
        static let folder1 = UUID()
        static let folder2 = UUID()
        static let rootA = FileManager.default.temporaryDirectory.appending(path: libA.uuidString, directoryHint: .isDirectory)
        static let rootB = FileManager.default.temporaryDirectory.appending(path: libB.uuidString, directoryHint: .isDirectory)
        static let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        static let t2 = Date(timeIntervalSince1970: 1_700_000_060)

        static func doc(_ id: UUID, title: String = "Note", body: String = "Body", modified: Date = t1) -> Document {
            Document(id: id, title: title, body: body, modified: modified)
        }
        static func folder(_ id: UUID, name: String = "Folder") -> LibraryFolder {
            LibraryFolder(id: id, name: name)
        }
        static func library(
            id: UUID = libA, name: String = "Vault", revision: UUID = rev1, root: URL = rootA,
            documents: [Document] = [doc(doc1)], folders: [LibraryFolder] = [folder(folder1)],
            hierarchical: Bool = true, markdownNative: Bool = true
        ) -> Library {
            Library(id: id, name: name, revision: revision, root: root, documents: documents,
                    folders: folders, hierarchical: hierarchical, markdownNative: markdownNative)
        }
    }

    @Test func rejectsCrossLibraryRootMismatchAndNonNative() {
        let prior = Fixture.library()
        #expect(MarkdownScanDecision.check(Fixture.library(id: Fixture.libB), against: prior) == .rejected)
        #expect(MarkdownScanDecision.check(Fixture.library(root: Fixture.rootB), against: prior) == .rejected)
        #expect(MarkdownScanDecision.check(Fixture.library(markdownNative: false), against: prior) == .rejected)
        #expect(MarkdownScanDecision.check(prior, against: Fixture.library(markdownNative: false)) == .rejected)
    }

    @Test func unchangedRequiresMatchingRevisionAndExactContents() {
        let prior = Fixture.library()
        #expect(MarkdownScanDecision.check(Fixture.library(), against: prior) == .unchanged)
        #expect(MarkdownScanDecision.check(Fixture.library(revision: Fixture.rev2), against: prior) == .apply)
    }

    @Test func appliesNativeRefreshExternalEditsRenamesAndMetadataTimestamps() {
        let prior = Fixture.library()
        let edited = Fixture.library(documents: [Fixture.doc(Fixture.doc1, body: "Edited")])
        let touched = Fixture.library(documents: [Fixture.doc(Fixture.doc1, modified: Fixture.t2)])
        let renamed = Fixture.library(name: "Renamed", folders: [Fixture.folder(Fixture.folder1, name: "Archive")])
        let refreshed = Fixture.library(revision: Fixture.rev2,
            documents: [Fixture.doc(Fixture.doc1), Fixture.doc(Fixture.doc2, title: "Second")],
            folders: [Fixture.folder(Fixture.folder1), Fixture.folder(Fixture.folder2, name: "Sub")])
        #expect(MarkdownScanDecision.check(edited, against: prior) == .apply)
        #expect(MarkdownScanDecision.check(touched, against: prior) == .apply)
        #expect(MarkdownScanDecision.check(renamed, against: prior) == .apply)
        #expect(MarkdownScanDecision.check(refreshed, against: prior) == .apply)
    }

    @Test func settlesOnRemovedDocumentUntilMatchingRevisionIsSettled() {
        let prior = Fixture.library(documents: [Fixture.doc(Fixture.doc1), Fixture.doc(Fixture.doc2)])
        let next = Fixture.library(revision: Fixture.rev2, documents: [Fixture.doc(Fixture.doc1)])
        #expect(MarkdownScanDecision.check(next, against: prior) == .settle)
        #expect(MarkdownScanDecision.check(next, against: prior, settled: Fixture.rev1) == .settle)
        #expect(MarkdownScanDecision.check(next, against: prior, settled: Fixture.rev3) == .settle)
        #expect(MarkdownScanDecision.check(next, against: prior, settled: Fixture.rev2) == .apply)
    }

    @Test func settlesOnRemovedFolderUntilMatchingRevisionIsSettled() {
        let prior = Fixture.library(folders: [Fixture.folder(Fixture.folder1), Fixture.folder(Fixture.folder2)])
        let next = Fixture.library(revision: Fixture.rev2, folders: [Fixture.folder(Fixture.folder1)])
        #expect(MarkdownScanDecision.check(next, against: prior) == .settle)
        #expect(MarkdownScanDecision.check(next, against: prior, settled: Fixture.rev3) == .settle)
        #expect(MarkdownScanDecision.check(next, against: prior, settled: Fixture.rev2) == .apply)
    }

    @Test func settlesWhenSameRevisionDropsDocumentOrFolder() {
        let prior = Fixture.library()
        let droppedDoc = Fixture.library(documents: [])
        let droppedFolder = Fixture.library(folders: [])
        #expect(MarkdownScanDecision.check(droppedDoc, against: prior) == .settle)
        #expect(MarkdownScanDecision.check(droppedDoc, against: prior, settled: Fixture.rev2) == .settle)
        #expect(MarkdownScanDecision.check(droppedDoc, against: prior, settled: Fixture.rev1) == .apply)
        #expect(MarkdownScanDecision.check(droppedFolder, against: prior) == .settle)
        #expect(MarkdownScanDecision.check(droppedFolder, against: prior, settled: Fixture.rev1) == .apply)
    }
}
