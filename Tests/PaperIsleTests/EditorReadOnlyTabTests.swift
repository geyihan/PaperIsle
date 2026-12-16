import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("主窗口只读标签")
struct EditorReadOnlyTabTests {
    private let document = Document(title: "展览", body: "é")
    private let libraryID = UUID()
    private let revision = UUID()
    private var root: URL { FileManager.default.temporaryDirectory.appending(path: libraryID.uuidString) }

    private func shelf(_ mode: AccessMode, id: UUID? = nil, root: URL? = nil,
                       revision: UUID? = nil, documents: [Document]? = nil) -> Shelf {
        let library = Library(id: id ?? libraryID, name: "画册", revision: revision ?? self.revision,
                              root: root ?? self.root, documents: documents ?? [document])
        return Shelf(library: library, mode: mode)
    }

    private func entry(_ shelf: Shelf) -> Entry {
        Entry(library: shelf.library, mode: shelf.mode, doc: document)
    }

    @Test("跨库同名文章各占一个标签，重复打开只切换，不改动旁边的编辑器")
    func deduplicateAndSwitch() throws {
        let shared = shelf(.readOnly)
        let sample = shelf(.example, id: UUID(), root: root.appending(path: "示例"))
        let shelves = [shared, sample]
        var state = EditorTabState()
        let writer = EditorSession(library: shelf(.local, id: UUID()).library, document: document, files: [])
        writer.input.body = "未保存的笔记"
        state.open(writer)
        try state.openReadOnly(entry(shared), in: shelves)
        let first = try #require(state.active)
        #expect(state.readingScope == .library(shared.id))
        try state.openReadOnly(entry(sample), in: shelves)
        let second = try #require(state.active)
        #expect(state.readingScope == .library(sample.id))
        state.select(nil)
        #expect(state.readingScope == nil)
        try state.openReadOnly(entry(shared), in: shelves)
        #expect(first.isReadOnly && second.isReadOnly && first !== second)
        #expect(state.active === first)
        #expect(state.tabs.map(\.id) == [writer.id, first.id, second.id])
        #expect(state.neighbor(TabPolicy.next) == second.id)
        state.remove(first)
        #expect(state.active === second)
        state.remove(second)
        #expect(state.active === writer)
        #expect(writer.input.body == "未保存的笔记" && writer.needsDecision)
    }

    @Test("只读标签不接收输入、写入、丢弃或退出暂存操作")
    func noWritingOrDrafts() async throws {
        for source in [shelf(.readOnly), shelf(.example)] {
            let tab = try #require(EditorSession(reading: entry(source), in: [source]))
            let input = tab.input
            tab.input.title = "替换标题"
            tab.input.body = ""
            tab.input.libraryID = UUID()
            tab.checkSource(in: nil)
            #expect(tab.input == input && !tab.sourceChanged)
            #expect(!tab.ready && !tab.needsDecision && !tab.canKeep && !tab.canSaveAsNewDraft)
            #expect(throws: Problem.self) { try tab.adopt(document, in: source.library, retainedDraft: false) }
            for action in [EditorSession.Action.save, .keep, .discard] {
                let accepted = await tab.finish(action)
                #expect(!accepted)
            }
            try await tab.stageForExit()
            #expect(tab.restorationDraft == nil && tab.draftIssue.isEmpty)
        }
    }

    @Test("挂载缺失、权限、路径、版本、文档标识或 UTF-8 字节变化都会关闭失效标签")
    func invalidateChangedDocument() throws {
        let shared = shelf(.readOnly)
        let reference = ReadOnlyTab(entry(shared))
        var changed = document
        changed.body = "e\u{301}"
        let invalid: [[Shelf]] = [
            [], [shared, shared], [shelf(.editor)], [shelf(.example)], [shelf(.readOnly, id: UUID())],
            [shelf(.readOnly, root: root.appending(path: "替换"))], [shelf(.readOnly, revision: UUID())],
            [shelf(.readOnly, documents: [])], [shelf(.readOnly, documents: [document, document])],
            [shelf(.readOnly, documents: [changed])]
        ]
        for shelves in invalid {
            var state = EditorTabState()
            let writer = EditorSession(library: shelf(.local, id: UUID()).library, document: document, files: [])
            state.open(writer)
            try state.openReadOnly(entry(shared), in: [shared])
            #expect(reference.resolve(in: shelves) == nil)
            let removed = state.pruneReadOnlyTabs(in: shelves)
            #expect(removed == 1 && state.selection == nil)
            #expect(state.tabs.count == 1 && state.tabs.first === writer)
            #expect(throws: Problem.self) { try state.openReadOnly(entry(shared), in: shelves) }
            #expect(state.selection == nil)
        }
    }

    @Test("可写库或已存在的编辑器不能被只读打开请求替换")
    func rejectWritableTargets() {
        let writable = shelf(.editor), shared = shelf(.readOnly)
        var state = EditorTabState()
        #expect(throws: Problem.self) { try state.openReadOnly(entry(writable), in: [writable]) }
        let writer = EditorSession(library: writable.library, document: document, files: [])
        state.open(writer)
        state.select(nil)
        #expect(throws: Problem.self) { try state.openReadOnly(entry(shared), in: [shared]) }
        #expect(state.tabs.first === writer && state.selection == nil)
    }

    @Test("只读页不进入最近关闭和启动恢复，保留原有编辑标签相对顺序")
    func writersOnlyRestoration() throws {
        let shared = shelf(.readOnly)
        let other = Document(title: "目录", body: "章节")
        let local = shelf(.local, id: UUID(), root: root.appending(path: "个人"), documents: [document, other])
        let shelves = [shared, local]
        var state = EditorTabState()
        let first = EditorSession(library: local.library, document: document, files: [])
        let second = EditorSession(library: local.library, document: other, files: [])
        state.open(first)
        try state.openReadOnly(entry(shared), in: shelves)
        let reader = try #require(state.active)
        state.open(second)
        let unchanged = state.pruneReadOnlyTabs(in: shelves)
        #expect(unchanged == 0 && state.active === second)
        state.select(reader.id)
        var closed = ClosedEditors()
        closed.remember(reader, in: state, shelves: shelves)
        #expect(closed.items.isEmpty)
        #expect(EditorWorkspace.Item(reader, library: shared.library) == nil)
        let saved = try #require(EditorWorkspace.capture(state, shelves: shelves))
        #expect(saved.items.map(\.key) == [first.key, second.key])
        #expect(saved.selected == nil && !saved.truncated)
        let restored = saved.restore(shelves: shelves, drafts: [])
        #expect(restored.tabs.map(\.key) == [first.key, second.key])
        #expect(restored.active == nil)
    }

    @Test("只读文章保留原件和目录入口，拒绝原件提取文字被替换")
    func attachmentLinks() throws {
        let source = Source(name: "图录.txt", digest: String(repeating: "a", count: 64),
                            segments: [Segment(locator: "第 1 行", text: "é")])
        var original = document
        original.sources = [source]
        let sample = shelf(.example, documents: [original])
        let entry = Entry(library: sample.library, mode: sample.mode, doc: original)
        let tab = try #require(EditorSession(reading: entry, in: [sample]))
        let live = try #require(tab.reading?.resolve(in: [sample]))
        let links = ReadingPage(entry: live, sourceID: nil).runs.compactMap(\.link)
        #expect(links.contains(.original(source.id)))
        #expect(!links.contains(.edit) && !links.contains(.summary))
        original.sources = [Source(id: source.id, name: source.name, digest: source.digest,
                                  segments: [Segment(locator: "第 1 行", text: "e\u{301}")])]
        #expect(tab.reading?.resolve(in: [shelf(.example, documents: [original])]) == nil)
    }

    @Test("摘录与选区操作绑定当前标签，不依赖知识库列表中选中的其他文档")
    func selectionOwnership() throws {
        let shared = shelf(.readOnly)
        let sample = shelf(.example, id: UUID(), root: root.appending(path: "示例"))
        let shelves = [shared, sample]
        let article = entry(shared), other = entry(sample)
        var state = EditorTabState()
        try state.openReadOnly(article, in: shelves)
        let first = try #require(state.active)
        #expect(state.permitsReading(article, from: first.id, selected: other, browsing: true, in: shelves))
        #expect(!state.permitsReading(other, from: first.id, selected: other, browsing: true, in: shelves))
        #expect(!state.permitsReading(article, from: first.id, selected: nil, browsing: true, in: []))
        let page = ReadingPage(entry: article, sourceID: nil)
        let range = (page.text as NSString).range(of: document.body)
        let clip = try ClippingAnchor.capture(entry: article, page: page, selection: range)
        #expect(clip.key == article.id && clip.quote == document.body)

        try state.openReadOnly(other, in: shelves)
        #expect(!state.permitsReading(article, from: first.id, selected: article, browsing: false, in: shelves))
        state.remove(first)
        try state.openReadOnly(article, in: shelves)
        #expect(!state.permitsReading(article, from: first.id, selected: nil, browsing: true, in: shelves))
        #expect(!state.permitsReading(article, from: nil, selected: article, browsing: false, in: shelves))

        state.select(nil)
        #expect(state.permitsReading(article, from: nil, selected: article, browsing: false, in: shelves))
        #expect(!state.permitsReading(article, from: nil, selected: other, browsing: false, in: shelves))
        #expect(!state.permitsReading(article, from: nil, selected: article, browsing: true, in: shelves))
    }

    @Test("同标识但已换版或改为可写的页面不能接收旧选区")
    func rejectStaleSelection() throws {
        let shared = shelf(.readOnly)
        let article = entry(shared)
        var state = EditorTabState()
        try state.openReadOnly(article, in: [shared])
        let reader = try #require(state.active)
        var changed = document
        changed.body = "e\u{301}"
        let stale = Entry(library: shared.library, mode: .readOnly, doc: changed)
        for candidate in [stale, entry(shelf(.editor)), entry(shelf(.readOnly, revision: UUID()))] {
            #expect(!state.permitsReading(candidate, from: reader.id, selected: nil, browsing: true, in: [shared]))
        }
        let writable = shelf(.editor)
        state.remove(reader)
        let writer = EditorSession(library: writable.library, document: document, files: [])
        state.open(writer)
        #expect(!state.permitsReading(entry(writable), from: writer.id, selected: nil, browsing: true, in: [writable]))
    }
}
