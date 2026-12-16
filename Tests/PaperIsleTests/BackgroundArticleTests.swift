import AppKit
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("在知识库后台打开文章")
struct BackgroundArticleTests {
    private enum Sample {
        static let library = "书店", folder = "书架", title = "读书笔记"
        static let body = "春季书单", other = "夏季书单", draft = "尚未定稿的书单"
        static let background: [NSEvent.ModifierFlags] = [.command, [.command, .capsLock]]
        static let foreground: [NSEvent.ModifierFlags] = [
            [], .capsLock, .option, .shift, .control,
            [.command, .option], [.command, .control], [.command, .shift, .capsLock]
        ]
    }

    private let first: Document
    private let second: Document
    private let book: Shelf
    private let shared: Shelf
    private var shelves: [Shelf] { [book, shared] }

    init() {
        let folder = LibraryFolder(name: Sample.folder)
        let a = Document(title: Sample.title, body: Sample.body)
        let b = Document(title: Sample.title, body: Sample.other, folderID: folder.id)
        func library() -> Library {
            let id = UUID()
            let path = FileManager.default.temporaryDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
            return Library(id: id, name: Sample.library, revision: UUID(), root: path,
                           documents: [a, b], folders: [folder])
        }
        first = a
        second = b
        book = Shelf(library: library(), mode: .local)
        shared = Shelf(library: library(), mode: .readOnly)
    }

    private func writer(_ document: Document) -> EditorSession {
        EditorSession(library: book.library, document: document, files: [])
    }

    private func entry(_ document: Document, in shelf: Shelf) -> Entry {
        Entry(library: shelf.library, mode: shelf.mode, doc: document)
    }

    @Test("仅 Command 单独按下触发后台打开，大小写锁定不改变结果")
    func modifiers() {
        for flags in Sample.background { #expect(TabOpening(modifiers: flags) == .background) }
        for flags in Sample.foreground { #expect(TabOpening(modifiers: flags) == .foreground) }
    }

    @Test("连续后台打开根目录和子目录的同名文章，知识库继续在前台")
    func appendFromLibrary() {
        var state = EditorTabState()
        let empty = state
        let a = writer(first), b = writer(second)
        state.open(a, opening: .background)
        state.open(b, opening: .background)
        #expect(state.tabs.map(\.id) == [a.id, b.id])
        #expect(state.selection == nil && state.active == nil)
        #expect(state.pendingVisits == [a.id, b.id])
        #expect(state.firstVisit(after: empty) == nil)
        #expect(!a.needsDecision && !b.needsDecision)
        #expect(state.neighbor(TabPolicy.next) == a.id)
        #expect(state.neighbor(TabPolicy.previous) == b.id)
    }

    @Test("重复请求不换页、不重排，也不覆盖前台尚未保存的输入")
    func repeatedRequests() {
        let a = writer(first), b = writer(second)
        var state = EditorTabState()
        state.open(a)
        a.input.body = Sample.draft
        state.open(b, opening: .background)
        let before = state
        state.open(writer(first), opening: .background)
        state.open(writer(second), opening: .background)
        #expect(state.tabs.map(\.id) == [a.id, b.id])
        #expect(state.orderVersion == before.orderVersion)
        #expect(state.active === a && a.needsDecision && a.input.body == Sample.draft)
        #expect(state.pendingVisits == [b.id])
        #expect(state.firstVisit(after: before) == nil)
    }

    @Test("异库同名且文档标识相同仍分开，重复只读请求保持原标签")
    func readOnlyIdentity() throws {
        var state = EditorTabState()
        let writable = writer(first)
        let article = entry(first, in: shared)
        state.open(writable, opening: .background)
        try state.openReadOnly(article, in: shelves, opening: .background)
        let reader = try #require(state.editor(for: article.id))
        let before = state
        try state.openReadOnly(article, in: shelves, opening: .background)
        #expect(reader.isReadOnly && !reader.needsDecision)
        #expect(state.selection == nil && state.orderVersion == before.orderVersion)
        #expect(state.tabs.map(\.id) == [writable.id, reader.id])
        #expect(state.pendingVisits == [reader.id, writable.id])
        try state.openReadOnly(article, in: shelves)
        #expect(state.active === reader && state.pendingVisits == [writable.id])
        #expect(state.firstVisit(after: before) == article.id)
    }

    @Test("调序与无效选择不记访问，首次选中才记一次，重复返回不再记录")
    func firstActivation() {
        var state = EditorTabState()
        let a = writer(first), b = writer(second)
        state.open(a, opening: .background)
        state.open(b, opening: .background)
        let initial = state
        state.move(b.id, onto: a.id)
        state.select(UUID())
        #expect(state.tabs.map(\.id) == [b.id, a.id])
        #expect(state.selection == nil && state.pendingVisits == initial.pendingVisits)
        #expect(state.firstVisit(after: initial) == nil)
        let reordered = state
        state.select(b.id)
        #expect(state.firstVisit(after: reordered) == b.key)
        #expect(state.pendingVisits == [a.id])
        state.select(nil)
        let returned = state
        state.open(writer(second), opening: .background)
        state.select(b.id)
        #expect(state.firstVisit(after: returned) == nil)
        #expect(state.pendingVisits == [a.id])
    }

    @Test("前台打开已在后台的文章激活原会话，默认前台新建不误记首次访问")
    func foregroundOpen() {
        var state = EditorTabState()
        let a = writer(first)
        state.open(a, opening: .background)
        let previous = state
        state.open(writer(first))
        #expect(state.active === a && state.pendingVisits.isEmpty)
        #expect(state.firstVisit(after: previous) == a.key)
        let visited = state
        state.open(writer(second))
        #expect(state.firstVisit(after: visited) == nil)
        #expect(state.active?.key.document == second.id && state.pendingVisits.isEmpty)
    }

    @Test("未查看就关闭不新增访问，重新打开仍恢复原槽位并选中")
    func closeBeforeVisit() throws {
        let a = writer(first), b = writer(second)
        var state = EditorTabState()
        var history = ClosedEditors()
        state.open(a, opening: .background)
        state.open(b, opening: .background)
        let previous = state
        history.remember(a, in: state, shelves: shelves)
        state.remove(a)
        #expect(state.selection == nil && state.pendingVisits == [b.id])
        #expect(state.firstVisit(after: previous) == nil)
        let reopened = history.reopen(in: &state, shelves: shelves, drafts: [])
        let replacement = try #require(reopened)
        #expect(state.active === replacement && replacement.key == a.key)
        #expect(state.tabs.map(\.id) == [replacement.id, b.id])
        #expect(history.items.isEmpty && state.pendingVisits == [b.id])
    }

    @Test("关闭当前标签后相邻后台文章成为前台，触发首次访问")
    func activateNeighborOnClose() {
        var state = EditorTabState()
        let a = writer(first), b = writer(second)
        state.open(a)
        state.open(b, opening: .background)
        let previous = state
        state.remove(a)
        #expect(state.active === b && state.pendingVisits.isEmpty)
        #expect(state.firstVisit(after: previous) == b.key)
        state.remove(b)
        #expect(state.selection == nil && state.tabs.isEmpty && state.pendingVisits.isEmpty)
    }

    @Test("卸载示例库只清除对应后台标签，不进入最近关闭或访问记录")
    func pruneReader() throws {
        let example = Shelf(library: shared.library, mode: .example)
        let article = entry(first, in: example)
        let writable = writer(second)
        var state = EditorTabState()
        state.open(writable, opening: .background)
        try state.openReadOnly(article, in: [book, example], opening: .background)
        let reader = try #require(state.editor(for: article.id))
        let before = state
        var history = ClosedEditors()
        history.remember(reader, in: state, shelves: [book, example])
        let removed = state.pruneReadOnlyTabs(in: [book])
        #expect(removed == before.tabs.count - state.tabs.count && history.items.isEmpty)
        #expect(state.tabs.map(\.id) == [writable.id] && state.pendingVisits == [writable.id])
        #expect(state.selection == nil && state.firstVisit(after: before) == nil)
    }

    @Test("拒绝失效挂载与同库写入会话冲突，保留原标签和访问状态")
    func rejectConflicts() {
        var state = EditorTabState()
        let writable = writer(first)
        state.open(writable, opening: .background)
        let prior = state
        let changed = Shelf(library: book.library, mode: .readOnly)
        #expect(throws: Problem.self) {
            try state.openReadOnly(entry(first, in: changed), in: [changed], opening: .background)
        }
        #expect(throws: Problem.self) {
            try state.openReadOnly(entry(first, in: shared), in: [book], opening: .background)
        }
        #expect(state.orderVersion == prior.orderVersion && state.selection == nil)
        #expect(state.tabs.first === writable && state.pendingVisits == prior.pendingVisits)
    }

    @Test("重启仅恢复可写文章顺序并停在知识库，不恢复待访问标记")
    func restart() throws {
        var state = EditorTabState()
        let a = writer(first), b = writer(second)
        state.open(b, opening: .background)
        try state.openReadOnly(entry(first, in: shared), in: shelves, opening: .background)
        state.open(a, opening: .background)
        let captured = try #require(EditorWorkspace.capture(state, shelves: shelves))
        let data = try JSONEncoder().encode(captured)
        let snapshot = try JSONDecoder().decode(EditorWorkspace.self, from: data)
        let restored = snapshot.restore(shelves: shelves, drafts: [])
        #expect(restored.tabs.map(\.key) == [b.key, a.key])
        #expect(restored.selection == nil && restored.pendingVisits.isEmpty)
        #expect(restored.tabs.allSatisfy { !$0.needsDecision && !$0.isReadOnly })
    }
}
