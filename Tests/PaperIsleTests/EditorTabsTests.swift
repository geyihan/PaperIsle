import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("主窗口笔记标签")
struct EditorTabsTests {
    private enum Sample {
        static let title = "共读会", note = "春天", extra = "夜读"
        static let digest = String(repeating: "a", count: 64)
        static let file = "签到单.txt"
        static let batch = 8
    }

    private func library(_ documents: [Document] = [], id: UUID = UUID()) -> Library {
        let root = FileManager.default.temporaryDirectory.appending(path: id.uuidString)
        return Library(id: id, name: Sample.title, revision: UUID(), root: root, documents: documents)
    }

    private func newTab() -> EditorSession {
        EditorSession(library: library(), document: Document(title: "", body: ""), files: [])
    }

    @Test("同名新笔记保持独立，切回目录和关闭相邻标签不替换当前会话")
    func orderAndSelection() {
        var state = EditorTabState()
        let a = newTab(), b = newTab(), c = newTab()
        for tab in [a, b, c] {
            state.open(tab)
            tab.input.title = Sample.title
        }
        #expect(state.tabs.count == 3)
        #expect(state.active === c)
        state.select(b.id)
        state.remove(b)
        #expect(state.active === c)
        state.remove(a)
        #expect(state.active === c)
        state.select(nil)
        #expect(state.selection == nil && state.tabs.count == 1)
        state.open(c)
        state.select(UUID())
        #expect(state.active === c)
        state.remove(c)
        #expect(state.active == nil && state.tabs.isEmpty)
    }

    @Test("已有文档以库和文档标识去重，保留原页未保存内容，跨库同标识不合并")
    func identity() {
        var state = EditorTabState()
        let doc = Document(title: Sample.title, body: Sample.note)
        let first = library([doc]), second = library([doc])
        let a = EditorSession(library: first, document: doc, files: [])
        let b = EditorSession(library: second, document: doc, files: [])
        state.open(a)
        a.input.body = Sample.extra
        state.open(b)
        state.open(EditorSession(library: first, document: doc, files: []))
        #expect(state.active === a)
        #expect(state.tabs.count == 2)
        #expect(state.active?.input.body == Sample.extra)
        #expect(state.editor(for: b.key) === b)
        #expect(b.input.body == Sample.note)
        #expect(a.needsDecision && !b.needsDecision)
    }

    @Test("正反向循环、空列表及非法步长都有定义")
    func cycle() {
        var state = EditorTabState()
        #expect(state.neighbor(TabPolicy.next) == nil)
        let a = newTab(), b = newTab(), c = newTab()
        for tab in [a, b, c] { state.open(tab) }
        #expect(state.neighbor(TabPolicy.next) == a.id)
        state.select(a.id)
        #expect(state.neighbor(TabPolicy.previous) == c.id)
        state.select(nil)
        #expect(state.neighbor(TabPolicy.next) == a.id)
        #expect(state.neighbor(TabPolicy.previous) == c.id)
        for step in [Int.min, .zero, Int.max] { #expect(state.neighbor(step) == nil) }
    }

    @Test("第一次保存采纳附件并建立新基准，第二次写入沿用文档标识，不重放导入和移除")
    func repeatedSaves() throws {
        let tab = newTab()
        let key = tab.key
        let oldID = tab.id
        let root = library(id: key.library).root
        tab.input.title = Sample.title
        tab.input.body = Sample.note
        tab.input.files = [root.appending(path: Sample.file)]
        let attachment = Source(name: Sample.file, digest: Sample.digest, segments: [])
        var saved = try tab.input.document(from: tab.original)
        saved.sources = [attachment]
        try tab.adopt(saved, in: library([saved], id: key.library), retainedDraft: false)
        #expect(tab.existing && !tab.needsDecision && tab.input.files.isEmpty)
        #expect(tab.key == key && tab.id == oldID)
        #expect(tab.attachmentCount == 1)
        tab.input.body += Sample.extra
        tab.input.removedIDs.insert(attachment.id)
        #expect(tab.needsDecision)
        var next = try tab.input.document(from: tab.original)
        #expect(next.sources == [attachment])
        next.sources = []
        try tab.adopt(next, in: library([next], id: key.library), retainedDraft: false)
        #expect(tab.input.removedIDs.isEmpty && !tab.needsDecision)
        #expect(tab.original.body == Sample.note + Sample.extra)
        #expect(tab.key == key && tab.id == oldID)
        #expect(tab.attachmentCount == .zero)
    }

    @Test("错误库、错误文档和内容已改变的保存结果均不能清空本次输入")
    func staleReceipt() throws {
        let tab = newTab()
        tab.input.title = Sample.title
        tab.input.body = "e\u{301}"
        let original = tab.original
        let snapshot = tab.input
        let saved = try snapshot.document(from: original)
        var altered = saved
        altered.body = "é"
        for store in [library([saved]), library([], id: tab.key.library), library([altered], id: tab.key.library)] {
            #expect(throws: Problem.self) { try tab.adopt(saved, in: store, retainedDraft: false) }
        }
        #expect(tab.original == original && !tab.existing && tab.needsDecision)
        #expect(tab.input == snapshot)
    }

    @Test("恢复未保存的新文档时按草稿去重，另存副本获得独立身份")
    func resume() throws {
        let original = newTab()
        original.input.title = Sample.title
        original.input.body = Sample.note
        let store = library(id: original.key.library)
        let record = try original.input.draft(id: original.id, library: store, original: original.original, existing: false)
        let resumed = EditorSession(library: store, document: original.original, files: [], recovered: record)
        let copy = EditorSession(library: store, document: Document(title: "", body: ""),
                                 files: [], recovered: record, asCopy: true)
        var state = EditorTabState()
        state.open(original)
        state.open(resumed)
        #expect(state.active === original)
        state.open(copy)
        #expect(state.tabs.count == 2 && state.active === copy)
        #expect(copy.input.body == original.input.body)
        #expect(copy.id != resumed.id && copy.key != resumed.key && copy.needsDecision)
    }

    @Test("并发暂存排队，等待中的写入不会把旧快照覆盖回去")
    func draftQueue() async {
        let queue = DraftWriteQueue()
        let held = queue.reserve()
        #expect(held)
        #expect(!queue.reserve())
        var revision = Int.zero
        let writers = (0..<Sample.batch).map { _ in
            Task { @MainActor in
                await queue.acquire()
                defer { queue.release() }
                let base = revision
                await Task.yield()
                revision = base + 1
            }
        }
        await Task.yield()
        #expect(revision == .zero)
        queue.release()
        for writer in writers { await writer.value }
        #expect(revision == Sample.batch && !queue.busy)
    }
}
