import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct PublicationPreviewTests {
    private let id = UUID()

    private func library(_ docs: [Document] = [], folders: [LibraryFolder] = [],
                         name: String = "交接资料") -> Library {
        Library(id: id, name: name, revision: UUID(), root: FileManager.default.temporaryDirectory,
                documents: docs, folders: folders)
    }

    @Test func allowsFirstEmptyPublicationButSuppressesAnUnchangedUpdate() throws {
        let initial = try PublicationPreview(previous: nil, next: library())
        #expect(initial.canPublish)
        #expect(!initial.shouldWarn)
        #expect(initial.rows.isEmpty)
        let unchanged = try PublicationPreview(previous: library(), next: library())
        #expect(!unchanged.canPublish)
        #expect(throws: Problem.self) {
            try PublicationPreview(previous: library(), next: Self().library())
        }
    }

    @Test func includesLibraryRenameAndEmptyFolderChangesWithStableDistinctRowKeys() throws {
        let folder = LibraryFolder(name: "存档")
        let empty = LibraryFolder(name: "空目录", parentID: folder.id)
        var updated = empty
        updated.profile = FolderProfile(summary: "简介变更", owner: "维护人")
        let replacement = LibraryFolder(name: empty.name, parentID: folder.id)
        let withProfile = try PublicationPreview(previous: library(folders: [folder, empty]),
                                                  next: library(folders: [folder, updated], name: "交接"))
        #expect(withProfile.modifications == 2)
        #expect(withProfile.rows.map(\.id) == [.library, .folder(empty.id)])
        #expect(withProfile.rows.first?.previousName == "交接资料")
        #expect(withProfile.rows.last?.path == folder.name)
        #expect(withProfile.canPublish)
        let doc = Document(id: replacement.id, title: empty.name, body: "")
        let swapped = try PublicationPreview(previous: library(folders: [folder, empty]),
                                            next: library([doc], folders: [folder, replacement]))
        #expect(swapped.rows.map(\.id) == [.folder(empty.id), .folder(replacement.id), .document(doc.id)])
        #expect(swapped.shouldWarn)
        #expect(swapped.removals == 1)
        #expect(swapped.additions == 2)
    }

    @Test func descendantChangesMirrorSubscriberAndRemovedRowsUsePriorPath() throws {
        let root = LibraryFolder(name: "原上级")
        let renamed = LibraryFolder(id: root.id, name: "新上级")
        let retained = Document(title: "资料", body: "正文", folderID: root.id)
        let removed = Document(title: retained.title, body: "已移出范围", folderID: root.id)
        let before = library([retained, removed], folders: [root])
        let after = library([retained], folders: [renamed])
        let preview = try PublicationPreview(previous: before, next: after)
        #expect(preview.modifications == 2)
        #expect(preview.rows.first?.id == .document(removed.id))
        #expect(preview.rows.first?.path == root.name)
        #expect(preview.rows.last?.id == .document(retained.id))
        #expect(preview.rows.last?.path == renamed.name)
        #expect(preview.shouldWarn)
    }

    @Test func warnsWhenLastReferenceToAnOriginalIsRemovedEvenWithoutDeletingADocument() throws {
        let item = Source(name: "合同.pdf", digest: "a", segments: [])
        let first = Document(title: "合同", body: "", sources: [item])
        let other = Document(title: "归档", body: "", sources: [item])
        var detached = first
        detached.sources = []
        let retained = try PublicationPreview(previous: library([first, other]), next: library([detached, other]))
        #expect(retained.originals == 1)
        #expect(!retained.shouldWarn)
        let removed = try PublicationPreview(previous: library([first]), next: library([detached]))
        #expect(removed.originals == 0)
        #expect(removed.retiredOriginals == 1)
        #expect(removed.shouldWarn)
        #expect(removed.removals == 0)
        #expect(removed.modifications == 1)
    }
}
