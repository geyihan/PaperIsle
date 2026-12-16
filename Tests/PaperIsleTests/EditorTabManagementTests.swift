import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("标签固定、批量关闭与检索")
struct EditorTabManagementTests {
    private enum Sample {
        static let library = "读书小组", other = "工作笔记", parent = "书评", child = "新书"
        static let title = "Café", body = "阅读心得", draft = "待核对", invalid = "\n"
        static let query = "读书小组 / 书评 / 新书 CAFE\u{301}", renamed = "读后感"
        static let separator = " ", word = "词", excess = 1
    }

    private let book: Shelf
    private let shared: Shelf
    private let a: EditorSession, b: EditorSession, c: EditorSession, d: EditorSession
    private var shelves: [Shelf] { [book, shared] }
    private var indexes: [UUID: LibraryIndex] {
        [book.id: LibraryIndex(book.library), shared.id: LibraryIndex(shared.library)]
    }

    init() {
        let parent = LibraryFolder(name: Sample.parent)
        let child = LibraryFolder(name: Sample.child, parentID: parent.id)
        let first = Document(title: Sample.title, body: Sample.body)
        let second = Document(title: Sample.title, body: Sample.body, folderID: parent.id)
        let third = Document(title: Sample.title, body: Sample.body, folderID: child.id)
        let fourth = Document(title: Sample.title, body: Sample.body)
        func library(_ name: String) -> Library {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            return Library(id: UUID(), name: name, revision: UUID(), root: root,
                           documents: [first, second, third, fourth], folders: [parent, child])
        }
        let local = library(Sample.library)
        book = Shelf(library: local, mode: .local)
        shared = Shelf(library: library(Sample.other), mode: .example)
        a = EditorSession(library: local, document: first, files: [])
        b = EditorSession(library: local, document: second, files: [])
        c = EditorSession(library: local, document: third, files: [])
        d = EditorSession(library: local, document: fourth, files: [])
    }

    private func opened(_ sessions: [EditorSession], opening: TabOpening = .foreground) -> EditorTabState {
        var state = EditorTabState()
        for session in sessions { state.open(session, opening: opening) }
        return state
    }

    private func reader() throws -> EditorSession {
        let entry = Entry(library: shared.library, mode: shared.mode, doc: c.original)
        return try #require(EditorSession(reading: entry, in: shelves))
    }

    @Test("固定按先后顺序靠左，取消固定回到普通组首位，前台和待访问状态保持")
    func pinOrdering() {
        var state = opened([a, b, c, d], opening: .background)
        state.select(a.id)
        let before = state
        state.togglePin(d.id)
        state.togglePin(b.id)
        #expect(state.tabs.map(\.id) == [d.id, b.id, a.id, c.id])
        #expect(state.pinned == [d.id, b.id])
        state.togglePin(d.id)
        #expect(state.tabs.map(\.id) == [b.id, d.id, a.id, c.id])
        #expect(state.pinned == [b.id])
        #expect(state.active === a && state.pendingVisits == before.pendingVisits)
        #expect(state.firstVisit(after: before) == nil)
    }

    @Test("固定使先前的拖动失效，拖放和菜单移动均不能跨固定分界")
    func boundaries() {
        var state = opened([a, b, c])
        let transfer = EditorTabTransfer(source: b.id, version: state.orderVersion)
        state.togglePin(a.id)
        #expect(state.dragSource([transfer]) == nil)
        #expect(state.adjacent(to: a.id, by: TabPolicy.next) == nil)
        #expect(state.adjacent(to: b.id, by: TabPolicy.previous) == nil)
        let version = state.orderVersion
        let rejected = state.move(a.id, onto: b.id)
        let stale = state.togglePin(d.id)
        #expect(!rejected && !stale && state.orderVersion == version)
        state.togglePin(b.id)
        let moved = state.move(b.id, onto: a.id)
        #expect(moved && state.tabs.map(\.id) == [b.id, a.id, c.id])
        #expect(state.neighbor(TabPolicy.previous) == a.id)
    }

    @Test("独立草稿替换原标签继承固定位置，单独关闭清理旧标识")
    func replacement() throws {
        var state = opened([a, b])
        state.togglePin(b.id)
        try state.replaceActive(b, with: c)
        #expect(state.pinned == [c.id] && state.tabs.first === c)
        state.remove(c)
        #expect(state.pinned.isEmpty && state.active === a)
    }

    @Test("固定顺序和选中项随可恢复标签重新绑定，只读不进入重启记录")
    func restart() throws {
        let readOnly = try reader()
        var state = opened([a, b, c, readOnly])
        state.togglePin(b.id)
        state.togglePin(readOnly.id)
        state.togglePin(c.id)
        state.select(c.id)
        let capture = try #require(EditorWorkspace.capture(state, shelves: shelves))
        let encoded = try JSONEncoder().encode(capture)
        let decoded = try JSONDecoder().decode(EditorWorkspace.self, from: encoded)
        let restored = decoded.restore(shelves: shelves, drafts: [])
        #expect(restored.tabs.map(\.key) == [b.key, c.key, a.key])
        #expect(restored.tabs.filter { restored.pinned.contains($0.id) }.map(\.key) == [b.key, c.key])
        #expect(restored.active?.key == c.key && restored.active !== c)
        #expect(!restored.pinned.contains(c.id))
    }

    @Test("单独关闭再恢复时，固定状态保留，普通项不会挤进新固定项之间")
    func reopenAfterRepinning() throws {
        var state = opened([a, b, c, d]), history = ClosedEditors()
        state.togglePin(c.id)
        history.remember(c, in: state, shelves: shelves)
        state.remove(c)
        history.remember(a, in: state, shelves: shelves)
        state.remove(a)
        state.togglePin(d.id)
        let regular = try #require(history.reopen(in: &state, shelves: shelves, drafts: []))
        let pinned = try #require(history.reopen(in: &state, shelves: shelves, drafts: []))
        #expect(state.tabs.map(\.key) == [c.key, d.key, a.key, b.key])
        #expect(state.pinned == [pinned.id, d.id] && !state.pinned.contains(regular.id))
    }

    @Test("关闭其他保护未保存、固定和目标项，保留仍在编辑的前台及输入")
    func batchProtection() {
        var state = opened([a, b, c, d]), history = ClosedEditors()
        state.togglePin(b.id)
        d.input.body = Sample.draft
        let closed = state.closeOthers(keeping: a, history: &history, shelves: shelves)
        #expect(closed.map(\.id) == [c.id] && state.tabs.map(\.id) == [b.id, a.id, d.id])
        #expect(state.active === d && d.input.body == Sample.draft)
        #expect(history.items.map(\.reference.key) == [c.key])
    }

    @Test("新建空白、保存错误、来源变更和失效目标都不触发误关")
    func unresolved() {
        let blank = EditorSession(library: book.library, document: Document(title: "", body: ""), files: [])
        var state = opened([a, b, c, blank]), history = ClosedEditors()
        b.error = Sample.draft
        c.checkSource(in: nil)
        let before = state.orderVersion
        #expect(state.closableOthers(keeping: a).isEmpty)
        let stale = state.closeOthers(keeping: d, history: &history, shelves: shelves)
        #expect(stale.isEmpty && history.items.isEmpty && state.orderVersion == before)
    }

    @Test("批量关闭只访问最终展示的标签，固定后台项不误记，按顺序可恢复")
    func batchVisitsAndRestore() {
        var state = opened([a, b, c, d], opening: .background), history = ClosedEditors()
        state.togglePin(d.id)
        state.select(a.id)
        let before = state
        let closed = state.closeOthers(keeping: b, history: &history, shelves: shelves)
        #expect(closed.map(\.id) == [a.id, c.id] && state.active === b)
        #expect(state.firstVisit(after: before) == b.key && state.pendingVisits == [d.id])
        for _ in closed { _ = history.reopen(in: &state, shelves: shelves, drafts: []) }
        #expect(state.tabs.map(\.key) == before.tabs.map(\.key))
        #expect(state.pinned == [d.id] && state.pendingVisits == [d.id])
    }

    @Test("知识库前台关闭只读标签不留历史，保留项不提前计访问")
    func closeBackgroundReader() throws {
        let readOnly = try reader()
        var state = opened([a, readOnly], opening: .background), history = ClosedEditors()
        let closed = state.closeOthers(keeping: a, history: &history, shelves: shelves)
        #expect(closed.first === readOnly && history.items.isEmpty)
        #expect(state.selection == nil && state.pendingVisits == [a.id])
    }

    @Test("检索用标题、库名和完整路径，组合字符和大小写等价，异库同标识分开")
    func paths() throws {
        let readOnly = try reader()
        let tabs = [readOnly, b, c, a]
        let result = try #require(OpenTabSearch.rows(Sample.query, tabs: tabs, shelves: shelves, indexes: indexes))
        #expect(result.map(\.id) == [c.id])
        let sharedRows = try #require(OpenTabSearch.rows(Sample.other, tabs: tabs, shelves: shelves, indexes: indexes))
        #expect(sharedRows.map(\.id) == [readOnly.id])
        let path = [Sample.library, Sample.parent, Sample.child].joined(separator: QuickOpenPolicy.breadcrumb)
        #expect(result.first?.location == path)
    }

    @Test("空搜索保留全部顺序，同路径同名区分短标识，笔记正文不参加匹配")
    func duplicateTitles() throws {
        let tabs = [d, a, b]
        let rows = try #require(OpenTabSearch.rows("", tabs: tabs, shelves: shelves, indexes: indexes))
        #expect(rows.map(\.id) == tabs.map(\.id))
        #expect(rows.compactMap(\.disambiguation) ==
                [QuickOpenTarget.document(d.key).identifier, QuickOpenTarget.document(a.key).identifier])
        let body = OpenTabSearch.rows(Sample.body, tabs: tabs, shelves: shelves, indexes: indexes)
        #expect(body?.isEmpty == true)
        d.input.title = Sample.renamed
        let renamed = OpenTabSearch.rows(Sample.renamed, tabs: tabs, shelves: shelves, indexes: indexes)
        #expect(renamed?.first?.session === d)
    }

    @Test("拒绝换行、超长和超出词数的搜索")
    func invalidQuery() {
        let tooLong = String(repeating: Sample.word, count: Policy.maxQuery + Sample.excess)
        let words = Array(repeating: Sample.word, count: QuickOpenPolicy.termLimit + Sample.excess)
        for query in [Sample.invalid, tooLong, words.joined(separator: Sample.separator)] {
            let result = OpenTabSearch.rows(query, tabs: [a], shelves: shelves, indexes: indexes)
            #expect(result == nil)
        }
    }
}
