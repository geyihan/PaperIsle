import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct EditorInputTests {
    private let folder = LibraryFolder(name: "工程")
    private let libraryID = UUID()
    private var root: URL { FileManager.default.temporaryDirectory.appending(path: libraryID.uuidString) }

    private func library(_ doc: Document) -> Library {
        Library(id: libraryID, name: "周报", revision: UUID(), root: root, documents: [doc], folders: [folder])
    }

    @Test func unfiledDestinationAndIncompleteFieldsSurviveRestart() throws {
        let doc = Document(title: "原笔记", body: "阶段一", folderID: folder.id)
        let lib = library(doc)
        var input = EditorInput(library: lib, original: doc, files: [], recovered: nil, asCopy: false)
        input.folderID = nil
        input.tags = "项目，"
        input.title = ""
        input.attributes = [.init(name: "进度", value: "")]
        let saved = try input.draft(id: UUID(), library: lib, original: doc, existing: true)
        let restored = EditorInput(library: lib, original: doc, files: [], recovered: saved, asCopy: false)
        #expect(restored == input && restored.folderID == nil)
        #expect(throws: Problem.self) { try restored.document(from: doc) }
        input.tags = "项目，实施"
        input.title = "已归档"
        input.attributes[0].value = "已验收"
        let result = try input.document(from: doc)
        #expect(result.tags == ["项目", "实施"])
        #expect(result.folderID == nil && result.id == doc.id && result.attributes["进度"] == "已验收")
    }

    @Test func restoresAttachmentRemindersWithoutReplayingAnyFileOperation() throws {
        let item = Source(name: "原说明.txt", digest: String(repeating: "a", count: 64), segments: [])
        let doc = Document(title: "资料", body: "内容", sources: [item], folderID: folder.id)
        let lib = library(doc)
        let url = root.appending(path: "外部原件.txt")
        var input = EditorInput(library: lib, original: doc, files: [url], recovered: nil, asCopy: false)
        input.removedIDs = [item.id]
        let saved = try input.draft(id: UUID(), library: lib, original: doc, existing: true)
        var restored = EditorInput(library: lib, original: doc, files: [], recovered: saved, asCopy: false)
        #expect(restored.files.isEmpty && restored.removedIDs.isEmpty)
        #expect(restored.needsAttachmentReview)
        #expect(throws: Problem.self) { try restored.document(from: doc) }
        restored.body += "继续编辑"
        let checkpoint = try restored.draft(id: saved.id, library: lib, original: doc, existing: true)
        #expect(checkpoint.fileNames == [url.lastPathComponent] && checkpoint.removedNames == [item.name])
        restored.pendingFiles = []
        restored.pendingRemovals = []
        #expect(try restored.document(from: doc).sources == [item])
    }

    @Test func copyingNeverCarriesForeignFolderIdentitySourcesOrLinkBindings() throws {
        let doc = Document(title: "手册", body: "见 [[目标]]", folderID: folder.id, references: ["目标":UUID()])
        let lib = library(doc)
        let input = EditorInput(library: lib, original: doc, files: [], recovered: nil, asCopy: false)
        let record = try input.draft(id: UUID(), library: lib, original: doc, existing: true)
        let other = Library(id: UUID(), name: "另一个库", revision: UUID(), root: root.appending(path: "不同"), documents: [])
        let new = Document(title: "", body: "")
        var copied = EditorInput(library: other, original: new, files: [], recovered: record, asCopy: true)
        let result = try copied.document(from: new)
        #expect(result.id != doc.id && result.id == new.id && result.body == doc.body)
        #expect(result.folderID == nil && result.sources.isEmpty && result.references.isEmpty)
        copied.folderID = folder.id
        copied.libraryID = lib.id
        #expect(copied.folderID == nil)
        #expect(throws: Problem.self) { try copied.draft(id: UUID(), library: other, original: new, existing: false) }
    }

    @Test func draftsSearchStaysWithinChosenDocumentAndValidatesInput() throws {
        let doc = Document(title: "进度", body: "一次复核", folderID: folder.id, tags: ["待整理"])
        let lib = library(doc)
        let input = EditorInput(library: lib, original: doc, files: [], recovered: nil, asCopy: false)
        let draft = try input.draft(id: UUID(), library: lib, original: doc, existing: true)
        for query in ["进度", "复核", "周报", "整理"] {
            let matches = try DraftSelection([draft], preferred: .init(library: lib.id, document: doc.id), query: query)
            #expect(matches.item(nil) == draft)
            let excluded = try DraftSelection([draft], preferred: .init(library: UUID(), document: doc.id), query: query)
            #expect(excluded.rows.isEmpty)
        }
        for invalid in ["\n", String(repeating: "a", count: Policy.maxQuery + 1)] {
            #expect(throws: Problem.self) { try DraftSelection([draft], preferred: nil, query: invalid) }
        }
    }
}
