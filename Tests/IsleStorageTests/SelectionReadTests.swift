import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct SelectionReadTests {
    @Test func selectedReadChecksManifestAndRequestedFilesWithoutReopeningUnrelatedAttachments() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var library = try LibraryStore.create(at: root, name: "选读测试")
        let note = Document(title: "笔记", body: "正文")
        let attached = Document(title: "带原件", body: "备注")
        let file = folder.appending(path: "材料.md")
        try Data("原件文字".utf8).write(to: file)
        library = try LibraryStore.save(note, in: library)
        library = try LibraryStore.save(attached, in: library, importing: [file])
        let manifest = root.appending(path: Policy.manifest)
        let stored = try LibraryFormat.Manifest.validated(Data(contentsOf: manifest))
        let page = try #require(stored.documents.first(where: { $0.id == attached.id }))
        let original = try #require(page.sources.first)
        let both = try LibraryStore.loadSelection(at: root, ids: [attached.id, note.id])
        #expect(both.documents == library.documents && both.revision == library.revision && both.id == library.id)
        #expect(throws: Problem.self) { try LibraryStore.loadSelection(at: root, ids: []) }
        #expect(throws: Problem.self) { try LibraryStore.loadSelection(at: root, ids: [note.id, UUID()]) }
        try Data("原件被替换".utf8).write(to: root.appending(path: original.path), options: .atomic)
        #expect(throws: Problem.self) { try LibraryStore.loadSelection(at: root, ids: [attached.id]) }
        #expect(throws: Problem.self) { try LibraryStore.load(at: root) }
        #expect(try LibraryStore.loadSelection(at: root, ids: [note.id]).documents.map(\.id) == [note.id])
        try Data().write(to: manifest, options: .atomic)
        #expect(throws: Problem.self) { try LibraryStore.loadSelection(at: root, ids: [note.id]) }
    }
}
