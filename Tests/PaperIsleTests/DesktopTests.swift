import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct DesktopTests {
    private func temp(_ action: (URL) throws -> Void) throws {
        let fs = FileManager.default
        let dir = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: dir) }
        try action(dir)
    }

    @Test func searchByScopeAndSource() throws {
        let source = Source(name: "入门.md", digest: "fixture", segments: [.init(locator: "第 4 行", text: "备用接口 alpha")])
        let draft = Document(title: "手册", body: "中文检索", sources: [source])
        let other = Document(title: "Alpha 项目", body: "正文")
        let personal = Library(id: UUID(), name: "个人", revision: UUID(), root: Desktop.home, documents: [draft])
        let sample = Library(id: UUID(), name: "共享", revision: UUID(), root: Desktop.home, documents: [other])
        let shelves = [Shelf(library: sample, mode: .example), Shelf(library: personal, mode: .local)]
        let key = EntryKey(library: personal.id, document: draft.id)
        var state = LocalState()
        state.favorites.insert(key)
        func values(_ q: String, _ scope: Scope = .all) -> [EntryKey] {
            Catalogue.entries(shelves: shelves, state: state, scope: scope, query: q).map(\.id)
        }
        #expect(values(" aLPha ").count == 2)
        #expect(values("alpha").first == key)
        #expect(values("中文") == [key])
        #expect(values("入门") == [key])
        #expect(values("备用接口", .library(sample.id)).isEmpty)
        #expect(values("", .saved) == [key])
        #expect(values(String(repeating: "a", count: Policy.maxQuery + 1)).isEmpty)
        #expect(!AccessMode.example.writable && !AccessMode.readOnly.writable)
    }

    @Test func distinguishSharedSelectionAcrossLibraries() throws {
        let note = Document(title: "访谈", body: "整理后的内容")
        let original = Library(id: UUID(), name: "笔记", revision: UUID(), root: Desktop.myLibrary, documents: [note])
        let shared = Library(id: UUID(), name: original.name, revision: UUID(),
                             root: Desktop.home.appending(path: "笔记 选集"), documents: [note])
        let shelves = [Shelf(library: original, mode: .local), Shelf(library: shared, mode: .readOnly)]
        let entries = Catalogue.entries(shelves: shelves, state: LocalState(), scope: .all, query: note.title)
        let first = try #require(entries.first { $0.library.id == original.id })
        let copy = try #require(entries.first { $0.library.id == shared.id })
        #expect(first.id != copy.id)
        #expect(first.listPreview(for: "", in: .all) == note.body)
        #expect(copy.listPreview(for: "", in: .all) == "笔记 选集 · 整理后的内容")
        #expect(copy.listPreview(for: "", in: .saved).hasPrefix(shelves[1].displayName))
        #expect(copy.listPreview(for: "", in: .library(shared.id)) == note.body)
    }

    @Test func settingsAndDocumentLinks() throws {
        try temp { dir in
            let file = dir.appending(path: "desktop.json")
            var state = LocalState()
            let key = EntryKey(library: UUID(), document: UUID())
            state.favorites.insert(key)
            state.last = key
            state.mounts = [Mount(id: key.library, path: dir.path, mode: .readOnly)]
            try state.save(to: file)
            let loaded = try LocalState.read(from: file)
            #expect(loaded.last == key)
            #expect(loaded.favorites.contains(key))
            #expect(loaded.mounts == state.mounts)
            let link = try #require(URL(string: key.link))
            #expect(Desktop.destination(link) == key)
            for suffix in ["/more", "?delete=true", "#bad"] {
                let url = try #require(URL(string: key.link + suffix))
                #expect(Desktop.destination(url) == nil)
            }
            state.mounts.append(contentsOf: state.mounts)
            try state.save(to: file)
            #expect(throws: Problem.self) { try LocalState.read(from: file) }
        }
    }

    @Test func removedDocumentsSurviveRelaunch() throws {
        try temp { dir in
            let library = try LibraryStore.create(at: dir.appending(path: "个人"), name: "个人")
            let note = Document(title: "保留标题", body: "恢复后仍能阅读")
            let saved = try LibraryStore.save(note, in: library)
            let trash = dir.appending(path: "备份")
            let slot = try RecoveryCopy.makeDestination(at: trash)
            let entry = try #require(saved.documents.first)
            _ = try LibraryStore.remove(entry, from: saved, backupAt: slot)
            let item = try #require(RecoveryCopy.list(at: trash).first)
            #expect(item.key.document == entry.id && item.key.library == saved.id)
            let empty = try LibraryStore.load(at: library.root)
            #expect(empty.documents.isEmpty)
            let restored = try LibraryStore.restore(from: item.url, in: empty)
            #expect(restored.documents.first?.body == note.body)
        }
    }

    @Test func bodyAndCodeAreKeptSeparate() {
        let body = "## 项目记录\n\n- 第一项\n- 第二项\n\n~~~swift\n# kept\n~~~"
        let chunks = Paragraph.parse(body)
        #expect(chunks.map(\.role) == [.heading, .body, .code])
        #expect(chunks.last?.text == "# kept")
        #expect(chunks.first?.text == "项目记录")
    }
}
