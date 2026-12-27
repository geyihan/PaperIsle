import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct SelectionReadTests {
    enum Layout: CaseIterable, Sendable {
        case flat, hierarchical, markdown

        func create(at root: URL) throws -> Library {
            if self == .markdown { return try LibraryStore.createMarkdown(at: root, name: Sample.library) }
            return try LibraryStore.create(at: root, name: Sample.library, hierarchical: self == .hierarchical)
        }

        func payload(in root: URL, for document: Document) throws -> URL {
            if self == .markdown {
                return root.appending(path: LibraryFormat.wiki).appending(path: document.title + MarkdownPolicy.markdown)
            }
            let manifest = try LibraryFormat.Manifest.validated(Data(contentsOf: root.appending(path: Policy.manifest)))
            let page = try #require(manifest.documents.first { $0.id == document.id })
            return root.appending(path: self == .hierarchical ? WikiLayout.record(for: page) : page.path)
        }
    }

    private enum Sample {
        static let library = "选读测试", title = "相同标题", original = "原库正文", replacement = "替换库正文"
        static let unrelated = "其他文章", revision = "修订后内容"
    }

    @Test("原路径被同名同文档标识的库替换，先拒绝库身份，再核对正文", arguments: Layout.allCases)
    func replacedMount(_ layout: Layout) throws {
        let fs = FileManager.default
        let base = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: base) }
        let root = base.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var note = Document(title: Sample.title, body: Sample.original)
        let initial = try LibraryStore.save(note, in: layout.create(at: root))
        try fs.moveItem(at: root, to: base.appending(path: initial.id.uuidString))
        note.body = Sample.replacement
        let replacement = try LibraryStore.save(note, in: layout.create(at: root))
        try #require(initial.id != replacement.id)
        let ids: Set<UUID> = [note.id]
        let selected = try LibraryStore.loadSelection(at: root, ids: ids, expectedLibraryID: replacement.id)
        #expect(selected.id == replacement.id && selected.revision == replacement.revision)
        #expect(selected.documents == replacement.documents)
        #expect(throws: Problem.self) {
            try LibraryStore.loadSelection(at: root, ids: ids, expectedLibraryID: initial.id)
        }

        // A forbidden hard link makes opening a payload fail distinctly from an identity mismatch.
        let article = try layout.payload(in: root, for: note)
        try fs.linkItem(at: article, to: base.appending(path: UUID().uuidString))
        for libraryID in [initial.id, replacement.id] {
            do {
                _ = try LibraryStore.loadSelection(at: root, ids: ids, expectedLibraryID: libraryID)
                Issue.record("选读未拒绝错误库标识或硬链接")
            } catch let error as Problem {
                let reason = libraryID == initial.id ? LibraryFormat.changed : MarkdownDisk.Rule.unsafe
                #expect(error.message == reason.message)
            }
        }
    }

    @Test("原生 Markdown 选读仍保留全库修订和重复标识校验")
    func markdownRevision() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fs.removeItem(at: root) }
        let note = Document(title: Sample.title, body: Sample.original)
        var other = Document(title: Sample.unrelated, body: Sample.original)
        let first = try LibraryStore.save(note, in: Layout.markdown.create(at: root))
        let both = try LibraryStore.save(other, in: first)
        other.body = Sample.revision
        let edited = try LibraryStore.save(other, in: both)
        let partial = try LibraryStore.loadSelection(at: root, ids: [note.id], expectedLibraryID: both.id)
        #expect(partial.revision == edited.revision && partial.revision != both.revision)
        #expect(partial.documents.map(\.id) == [note.id])
        let source = try Layout.markdown.payload(in: root, for: other)
        let duplicate = source.deletingLastPathComponent().appending(path: UUID().uuidString + MarkdownPolicy.markdown)
        try fs.copyItem(at: source, to: duplicate)
        #expect(throws: Problem.self) {
            try LibraryStore.loadSelection(at: root, ids: [note.id], expectedLibraryID: both.id)
        }
    }

    @Test func selectedReadChecksManifestAndRequestedFilesWithoutReopeningUnrelatedAttachments() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var library = try LibraryStore.create(at: root, name: Sample.library)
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
        let selected = try LibraryStore.loadSelection(at: root, ids: [note.id], expectedLibraryID: library.id)
        #expect(selected.documents.map(\.id) == [note.id] && selected.revision == library.revision)
        try Data().write(to: manifest, options: .atomic)
        #expect(throws: Problem.self) { try LibraryStore.loadSelection(at: root, ids: [note.id]) }
    }
}
