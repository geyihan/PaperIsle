import Foundation
import IsleCore
import IsleStorage
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("Markdown 外部变动与本机草稿", .timeLimit(.minutes(1)))
struct MarkdownMonitorTests {
    private enum Sample {
        static let name = "练习", title = "章节", body = "旧正文", external = "外部版本", local = "本机版本"
        static let path = "Wiki/章节.md", moved = "Wiki/第二章.md", temporary = "写入临时文件"
        static let permissions = 0o700, burst = 12
        static let timeout: Duration = .seconds(14), step: Duration = .milliseconds(25)
    }

    @MainActor
    private struct Fixture {
        let model: Workspace
        let library: Library
        let note: Document
        let loads = OSAllocatedUnfairLock(initialState: 0)
        var file: URL { library.root.appending(path: Sample.path) }
        var current: Library? { model.shelves.first { $0.id == library.id }?.library }
        var count: Int { loads.withLock { $0 } }

        init(_ home: URL, live: Bool, mode: AccessMode) throws {
            let files = WorkspaceFiles(home: home)
            let root = home.appending(path: Sample.name, directoryHint: .isDirectory)
            let created = try LibraryStore.createMarkdown(at: root, name: Sample.name)
            library = try LibraryStore.save(Document(title: Sample.title, body: Sample.body), in: created)
            note = try #require(library.documents.first)
            var state = LocalState()
            state.examples = false
            try state.register(Shelf(library: library, mode: mode))
            try state.save(to: files.settings)
            model = Workspace(files: files)
            model.markdownMonitor = MarkdownMonitor(model, live: live) { [loads] url in
                loads.withLock { $0 += 1 }
                return try LibraryStore.load(at: url)
            }
        }

        func wait(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + Sample.timeout
            while !ready() {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: Sample.step)
            }
        }

        func edit() throws {
            let text = try String(contentsOf: file, encoding: .utf8)
            try Data(text.replacingOccurrences(of: Sample.body, with: Sample.external).utf8).write(to: file, options: .atomic)
        }

        func signal() { model.markdownMonitor.signal(library.id) }
    }

    private func isolated(live: Bool = false, mode: AccessMode = .editor,
                          _ run: (Fixture) async throws -> Void) async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: Sample.permissions])
        defer { try? FileManager.default.removeItem(at: home) }
        let f = try Fixture(home, live: live, mode: mode)
        defer { f.model.markdownMonitor.synchronize([]) }
        f.model.refresh()
        try await f.wait { !f.model.inProgress && !f.model.busySearching && f.model.indexStatus == .ready }
        try #require(f.current?.revision == f.library.revision)
        try await run(f)
    }

    @Test("合并事件后只扫描一次，干净标签原位更新，选中和置顶不变")
    func burst() async throws {
        try await isolated { f in
            f.model.openEditor(f.library, f.note, [])
            let old = try #require(f.model.activeEditor)
            let pinned = f.model.tabState.togglePin(old.id)
            #expect(pinned)
            try f.edit()
            for _ in 0..<Sample.burst { f.signal() }
            try await f.wait { f.model.activeEditor?.input.body == Sample.external }
            let next = try #require(f.model.activeEditor)
            #expect(next.key == old.key && next !== old)
            #expect(f.model.tabState.pinned.contains(next.id))
            #expect(!next.needsDecision && !next.sourceChanged && f.count == 1)
            #expect(f.model.editorTabs.count == 1 && f.model.drafts?.items.isEmpty == true)
        }
    }

    @Test("磁盘先变，自动暂存前仍保留原文指纹，不允许旧稿覆盖原文")
    func conflict() async throws {
        try await isolated { f in
            f.model.openEditor(f.library, f.note, [])
            let editor = try #require(f.model.activeEditor)
            editor.input.body = Sample.local
            try f.edit()
            let bytes = try Data(contentsOf: f.file)
            let current = try LibraryStore.load(at: f.library.root)
            let update = try MarkdownRefresh(next: current, prior: f.library)
            f.model.applyMarkdown(update, to: Shelf(library: f.library, mode: .editor).mount)
            #expect(editor.sourceChanged && !editor.ready && editor.canKeep)
            #expect(editor.input.body == Sample.local && editor.original.body == Sample.body)
            try await f.wait { editor.restorationDraft?.body == Sample.local }
            let draft = try #require(editor.restorationDraft)
            #expect(draft.matches(f.library) && !draft.matches(current))
            #expect(await editor.finish(.save) == false)
            #expect(await editor.finish(.keep))
            #expect(try Data(contentsOf: f.file) == bytes)
            let store = try DraftStore.load(home: f.model.files.home)
            #expect(store.items.first?.body == Sample.local)
            #expect(f.current?.documents.first?.body == Sample.external)
        }
    }

    @Test("暂时移走后出现同标识的新文件，不发布中间空库")
    func atomicReplacement() async throws {
        try await isolated { f in
            let temp = f.model.files.home.appending(path: Sample.temporary)
            try FileManager.default.moveItem(at: f.file, to: temp)
            f.signal()
            try await f.wait { f.count >= 1 }
            #expect(f.current?.documents.first?.id == f.note.id)
            let moved = f.library.root.appending(path: Sample.moved)
            try FileManager.default.moveItem(at: temp, to: moved)
            f.signal()
            try await f.wait { f.current?.documents.first?.title != Sample.title }
            #expect(f.current?.documents.first?.id == f.note.id)
        }
    }

    @Test("真实删除需稳定复扫。编辑中的标签还能保存本机草稿")
    func deletion() async throws {
        try await isolated { f in
            f.model.openEditor(f.library, f.note, [])
            let session = try #require(f.model.activeEditor)
            session.input.body = Sample.local
            try FileManager.default.removeItem(at: f.file)
            f.signal()
            try await f.wait { f.current?.documents.isEmpty == true }
            #expect(f.count >= 2 && session.sourceChanged)
            #expect(await session.finish(.keep))
            #expect(f.model.drafts?.items.first?.body == Sample.local)
        }
    }

    @Test("手动刷新遇到无效文档仍保留已挂载内容，恢复后自动扫描可读")
    func incomplete() async throws {
        try await isolated { f in
            let bytes = try Data(contentsOf: f.file)
            try Data("---\npaperisle-id: invalid\n---\n".utf8).write(to: f.file, options: .atomic)
            f.model.refresh()
            try await f.wait { !f.model.inProgress }
            #expect(f.model.errorMessage != nil)
            #expect(f.current?.revision == f.library.revision)
            try bytes.write(to: f.file, options: .atomic)
            try f.edit()
            f.signal()
            try await f.wait { f.current?.documents.first?.body == Sample.external }
        }
    }

    @Test("阅读页写作工具关闭前不重建阅读页，关闭后处理已收到的变动")
    func writingSheet() async throws {
        try await isolated { f in
            let entry = Entry(library: f.library, mode: .editor, doc: f.note)
            let session = ReadingSession(entry: entry, history: f.model.readingHistory)
            let range = NSRange(location: .zero, length: f.note.body.utf16.count)
            session.writing = WritingTextSelection(in: f.note.body, range: range, revision: f.library.revision)
            try #require(session.writing != nil)
            f.model.writingReader = session
            try f.edit()
            f.signal()
            f.model.refresh()
            #expect(!f.model.inProgress && !f.model.canRefreshMarkdown(f.library.id))
            try await Task.sleep(for: MarkdownWatchPolicy.settle)
            #expect(f.current?.revision == f.library.revision && f.count == 0)
            session.writing = nil
            try await f.wait { f.current?.documents.first?.body == Sample.external }
        }
    }

    @Test("移除挂载后迟到的事件不会把资料加回来")
    func unmount() async throws {
        try await isolated { f in
            f.signal()
            try f.model.remove(f.library.id)
            f.signal()
            try await Task.sleep(for: MarkdownWatchPolicy.settle)
            #expect(f.count == 0 && f.current == nil)
        }
    }

    @Test("只读标签跟随外部刷新且不转为编辑模式")
    func reader() async throws {
        try await isolated(mode: .readOnly) { f in
            let entry = Entry(library: f.library, mode: .readOnly, doc: f.note)
            f.model.openReadOnlyTab(entry)
            try #require(f.model.activeEditor?.isReadOnly == true)
            try f.edit()
            f.signal()
            try await f.wait { f.current?.documents.first?.body == Sample.external }
            #expect(f.model.activeEditor?.isReadOnly == true)
            #expect(f.model.activeReader?.doc.body == Sample.external)
        }
    }

    @Test("真实 FSEvents 监听原子替换，初始核对完成后无需手动提示")
    func eventStream() async throws {
        try await isolated(live: true) { f in
            try await f.wait { f.count > 0 }
            try #require(f.model.markdownNotices[f.library.id] == nil)
            try await Task.sleep(for: MarkdownWatchPolicy.debounce)
            let initial = f.count
            try f.edit()
            try await f.wait { f.current?.documents.first?.body == Sample.external }
            #expect(f.count > initial)
        }
    }
}
