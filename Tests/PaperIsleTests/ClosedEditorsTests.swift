import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("重新打开关闭的笔记")
struct ClosedEditorsTests {
    private enum Sample {
        static let title = "春日集市", body = "邀请附近的书店"
        static let revision = "约定新的时间"
        static let excess = 3
    }

    @MainActor private struct Fixture {
        var a = Document(title: Sample.title, body: Sample.body)
        var b = Document(title: Sample.title, body: Sample.body)
        var c = Document(title: Sample.title, body: Sample.body)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let id = UUID()
        var library: Library {
            Library(id: id, name: Sample.title, revision: UUID(), root: root, documents: [a, b, c])
        }
        var shelves: [Shelf] { [Shelf(library: library, mode: .local)] }
        func tab(_ original: Document, record: DraftRecord? = nil) -> EditorSession {
            EditorSession(library: library, document: original, files: [], recovered: record)
        }
        func record(_ original: Document, existing: Bool) throws -> DraftRecord {
            try DraftRecord(id: UUID(), library: library, original: original, existing: existing,
                            folderID: nil, title: Sample.title, body: Sample.revision, tags: "",
                            attributes: [], fileNames: [], removedNames: [])
        }
    }

    @Test("按关闭的逆序重新打开，回到原来位置，保留其他编辑器实例")
    func reverse() throws {
        let f = Fixture(), a = f.tab(f.a), b = f.tab(f.b), c = f.tab(f.c)
        var state = EditorTabState(), history = ClosedEditors()
        for tab in [a, b, c] { state.open(tab) }
        for tab in [b, a] {
            history.remember(tab, in: state, shelves: f.shelves)
            state.remove(tab)
        }
        for expected in [a, b] {
            let next = try #require(history.reopen(in: &state, shelves: f.shelves, drafts: []))
            #expect(state.active === next && next.key == expected.key && next !== expected)
        }
        #expect(state.tabs.map(\.key) == [a.key, b.key, c.key])
        #expect(state.tabs.last === c && history.items.isEmpty)
    }

    @Test("恢复新稿时精确匹配标识，已删除草稿不能再次打开")
    func newNote() throws {
        let f = Fixture(), blank = Document(title: "", body: "")
        let record = try f.record(blank, existing: false)
        var state = EditorTabState(), history = ClosedEditors()
        let tab = f.tab(blank, record: record)
        state.open(tab)
        history.remember(tab, in: state, shelves: f.shelves)
        state.remove(tab)
        let next = try #require(history.reopen(in: &state, shelves: f.shelves, drafts: [record]))
        #expect(next.input.body == record.body && next.needsDecision && next.id == record.id)
        history.remember(next, in: state, shelves: f.shelves)
        state.remove(next)
        let missing = history.reopen(in: &state, shelves: f.shelves, drafts: [])
        #expect(missing == nil && state.tabs.isEmpty && history.items.isEmpty)
    }

    @Test("空白标签、重复打开和改成只读的知识库均不会产生第二份编辑器")
    func unavailable() {
        let f = Fixture(), a = f.tab(f.a), blank = f.tab(Document(title: "", body: ""))
        var state = EditorTabState(), history = ClosedEditors()
        state.open(blank)
        history.remember(blank, in: state, shelves: f.shelves)
        #expect(history.items.isEmpty)
        state.open(a)
        history.remember(a, in: state, shelves: f.shelves)
        let existing = history.reopen(in: &state, shelves: f.shelves, drafts: [])
        #expect(existing == nil && state.active === a)
        history.remember(a, in: state, shelves: f.shelves)
        state.remove(a)
        let readOnly = [Shelf(library: f.library, mode: .readOnly)]
        let rejected = history.reopen(in: &state, shelves: readOnly, drafts: [])
        #expect(rejected == nil && state.active === blank)
    }

    @Test("上限和重复记录按文档身份处理，同名文档各自保留")
    func limit() {
        let f = Fixture()
        var state = EditorTabState(), history = ClosedEditors()
        let docs = (0..<(ClosedEditors.limit + Sample.excess)).map { _ in
            Document(title: Sample.title, body: Sample.body)
        }
        let library = Library(id: f.id, name: Sample.title, revision: UUID(), root: f.root, documents: docs)
        let shelves = [Shelf(library: library, mode: .local)]
        for doc in docs {
            let tab = EditorSession(library: library, document: doc, files: [])
            state.open(tab)
            history.remember(tab, in: state, shelves: shelves)
            history.remember(tab, in: state, shelves: shelves)
            state.remove(tab)
        }
        #expect(history.items.map(\.reference.key.document) == Array(docs.dropFirst(Sample.excess)).map(\.id))
    }

    @Test("关闭前复查草稿文件，外部增写其他草稿不阻碍关闭，目标消失则拒绝")
    func verifyDraft() throws {
        let f = Fixture()
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let a = try f.record(f.a, existing: true), b = try f.record(f.b, existing: true)
        let store = try DraftStore.load(home: f.root).saving(a)
        try store.verify([a])
        let modified = try store.saving(b)
        try store.verify([a])
        _ = try modified.removing(a.id)
        #expect(throws: Problem.self) { try store.verify([a]) }
        #expect(try DraftStore.load(home: f.root).items == [b])
    }
}
