import AppKit
import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("知识库原位阅读与编辑", .serialized)
struct LibraryArticleTests {
    private enum Sample {
        static let local = "文集", shared = "借阅", chapter = "分卷"
        static let title = "序言", body = "初稿", child = "分卷序言", revised = "校订稿"
        static let firstVisit = 1
        static let timeout = Duration.seconds(10)
        static let poll = Duration.milliseconds(5)
    }

    private struct Seed {
        let root: Scope
        let child: UUID
        let shared: Scope?
    }

    private func settle(_ model: Workspace) async throws {
        let deadline = ContinuousClock.now.advanced(by: Sample.timeout)
        while model.busySearching || model.inProgress || model.indexStatus == .working {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: Sample.poll)
        }
        try #require(model.errorMessage == nil)
    }

    private func isolated(shared: Bool = false, sibling: Bool = false,
                          _ run: (Workspace, Seed, Entry) async throws -> Void) async throws {
        try await WorkspaceTestStartup.run(prepare: { files in
            let book = try LibraryStore.create(at: files.myLibrary, name: Sample.local, hierarchical: true)
            let folder = LibraryFolder(name: Sample.chapter)
            let direct = Document(title: Sample.title, body: Sample.body)
            let nested = Document(title: Sample.title, body: Sample.child, folderID: folder.id)
            let grouped = try LibraryStore.organize(.create(folder), in: book)
            var local = try LibraryStore.save(nested, in: LibraryStore.save(direct, in: grouped))
            if sibling {
                local = try LibraryStore.save(Document(title: Sample.chapter, body: Sample.revised), in: local)
            }
            var state = LocalState(examples: false)
            var other: Scope?
            if shared {
                let root = files.home.appending(path: Sample.shared, directoryHint: .isDirectory)
                let source = try LibraryStore.create(at: root, name: Sample.shared, hierarchical: true)
                let mounted = try LibraryStore.save(direct, in: source)
                try state.register(Shelf(library: mounted, mode: .readOnly))
                other = .library(mounted.id)
            }
            state.rememberBrowse(.library(local.id), surface: .home)
            try state.save(to: files.settings)
            return Seed(root: .library(local.id), child: folder.id, shared: other)
        }) { model, seed in
            // The headless startup helper runs refresh() directly. Enable the
            // same history recording gate that launch() sets for the window.
            model.started = true
            try #require(model.browsing && model.showingHome && model.scope == seed.root)
            let entry = try #require(model.folderArticles.first { $0.doc.body == Sample.body })
            try #require(model.drafts != nil)
            try await run(model, seed, entry)
        }
    }

    @Test("原位组合输入阻止侧栏切换，结束后正常返回目录")
    func pendingInputBlocksSidebarOnlyWhileActive() async throws {
        try await isolated { model, seed, entry in
            model.openFolderArticle(entry)
            let editor = try #require(model.libraryEditor)
            let session = MarkdownSession()
            let view = MarkdownTextView(frame: .zero)
            defer { withExtendedLifetime((session, view)) {} }
            session.view = view
            editor.markdown = session
            view.updatingMark = true
            model.setScope(.all)
            #expect(model.scope == seed.root && model.libraryEditor === editor)
            #expect(!editor.needsDecision && editor.pendingInput)
            view.updatingMark = false
            model.setScope(.all)
            #expect(model.scope == .all && model.editorTabs.isEmpty)
            try await settle(model)
        }
    }

    private final class OriginalDelegate: NSObject, NSWindowDelegate {
        var receivedMove = false
        func windowShouldClose(_ sender: NSWindow) -> Bool { false }
        func windowDidMove(_ notification: Notification) { receivedMove = true }
    }

    @Test("隐藏编辑器窗口保留原代理的关闭否决和其他回调，卸载不覆盖后来安装的代理")
    func windowDelegateLifecycle() async throws {
        try await isolated { model, _, _ in
            let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.delegate = nil; window.close() }
            let original = OriginalDelegate()
            let replacement = OriginalDelegate()
            let host = EditorWindowBridge.Host(model: model)
            window.delegate = original
            window.contentView = host
            let installed = try #require(window.delegate)
            #expect(installed !== original)
            #expect(installed.windowShouldClose?(window) == false)
            original.receivedMove = false
            installed.windowDidMove?(Notification(name: NSWindow.didMoveNotification, object: window))
            #expect(original.receivedMove)
            window.contentView = nil
            #expect(window.delegate === original)
            window.contentView = host
            #expect(window.delegate !== original)
            window.delegate = replacement
            host.uninstall()
            #expect(window.delegate === replacement)
        }
    }

    @Test("窗口、应用及单独关标签前，未生成草稿的后台输入先恢复到前台")
    func hiddenInputPreventsFastClose() async throws {
        try await isolated { model, _, entry in
            model.openFolderArticle(entry)
            let editor = try #require(model.libraryEditor)
            let session = MarkdownSession()
            let view = MarkdownTextView(frame: .zero)
            defer { withExtendedLifetime((session, view)) {} }
            session.view = view
            editor.markdown = session
            view.updatingMark = true
            // Simulate a selection change outside the guarded sidebar path.
            model.tabState.select(nil)
            try #require(model.activeEditor == nil && editor.pendingInput && !editor.needsDecision)
            let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let bridge = EditorWindowBridge.Host(model: model)
            #expect(!bridge.windowShouldClose(window))
            #expect(model.activeEditor === editor)
            model.tabState.select(nil)
            #expect(model.editorTermination(NSApplication.shared) == .terminateCancel)
            #expect(model.activeEditor === editor)
            model.tabState.select(nil)
            model.closeEditor(editor)
            #expect(model.activeEditor === editor && model.closingEditor == nil)
            view.updatingMark = false
            model.closeEditor(editor)
            #expect(model.editorTabs.isEmpty)
        }
    }

    @Test("单击可写文章直接原位编辑，返回沿用目录和查询结果")
    func editOnClick() async throws {
        try await isolated { model, seed, entry in
            let request = model.selection.search.generation
            let rows = model.results.map(\.id)
            model.openFolderArticle(entry)
            let editor = try #require(model.libraryEditor)
            #expect(model.activeEditor === editor && editor.key == entry.id && editor.input.body == Sample.body)
            #expect(!model.browsing && model.current == entry.id && model.selection.article?.id == entry.id)
            #expect(model.visibleEditorTabs.isEmpty && model.visibleTabSelection == nil && model.panel == nil)
            #expect(model.scope == seed.root && model.selection.search.generation == request)
            model.returnToLibrary()
            #expect(model.browsing && model.scope == seed.root && model.editorTabs.isEmpty)
            #expect(model.results.map(\.id) == rows && model.selection.search.generation == request)
        }
    }

    @Test("修改状态按原始字节判断，撤销和保存后重新以当前原文为准")
    func exactEditState() async throws {
        try await isolated { model, _, entry in
            model.openFolderArticle(entry)
            let editor = try #require(model.libraryEditor)
            let composed = "\u{e9}"
            let decomposed = "e\u{301}"
            editor.input.body = composed
            let saved = await editor.finish(.save)
            try #require(saved && !editor.hasEdits)
            editor.input.body = decomposed
            #expect(editor.hasEdits && editor.needsDecision)
            editor.input.body = composed
            #expect(!editor.hasEdits)
            editor.input.title = Sample.revised
            #expect(editor.hasEdits)
            editor.input.title = entry.doc.title
            #expect(!editor.hasEdits)
            // An undo can race a previous draft write. Verify the queued
            // checkpoint has settled before expecting a prompt-free close.
            let deadline = ContinuousClock.now.advanced(by: Sample.timeout)
            while editor.needsDecision {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: Sample.poll)
            }
            try #require(model.drafts?.items.isEmpty == true)
            model.showDirectory()
            #expect(model.editorTabs.isEmpty && model.browsing)
        }
    }

    @Test("明确选择阅读及历史前进后退复用原目录，不创建编辑器或重新查询")
    func readAndReturn() async throws {
        try await isolated { model, seed, entry in
            let request = model.selection.search.generation
            let order = model.tabState.orderVersion
            let rows = model.results.map(\.id)
            let page = try #require(model.trailStop)
            model.browseTrail.record(page)
            model.readFolderArticle(entry)
            #expect(!model.browsing && model.selected?.id == entry.id && model.activeReader?.id == entry.id)
            #expect(model.local.last == entry.id)
            #expect(model.activeEditorID == nil && model.editorTabs.isEmpty && model.libraryEditor == nil)
            #expect(model.scope == seed.root && model.selection.search.generation == request)
            let article = try #require(model.trailStop)
            model.browseTrail.record(article)
            model.travel(.back)
            #expect(model.browsing && model.trailStop == page)
            model.travel(.forward)
            #expect(!model.browsing && model.trailStop == article && model.selected?.id == entry.id)
            model.returnToLibrary()
            #expect(model.browsing && model.scope == seed.root && model.activeReader == nil)
            #expect(model.selection.search.generation == request && !model.busySearching)
            #expect(model.results.map(\.id) == rows && model.tabState.orderVersion == order)
        }
    }

    @Test("父目录查询完成时保留展开项原文，失效预览不能再次打开")
    func previewDuringSearch() async throws {
        try await isolated { model, seed, direct in
            let shelf = try #require(model.scopedShelf)
            let index = try #require(model.scopedIndex)
            model.toggleFolderPreview(seed.child, in: seed.root, shelf: shelf)
            let preview = try #require(model.folderPreview)
            let child = try #require(preview.articles(in: shelf, index: index).first)
            try #require(child.doc.body == Sample.child)
            model.search()
            let request = model.selection.search.generation
            try #require(model.busySearching)
            model.openFolderArticle(child, preview: preview)
            try await settle(model)
            #expect(!model.browsing && model.selected?.id == child.id && model.current == child.id)
            #expect(model.results.map(\.id) == [direct.id])
            #expect(model.scope == seed.root && model.libraryEditor?.key == child.id && model.visibleEditorTabs.isEmpty)
            model.showDirectory()
            #expect(model.browsing && model.folderPreview == preview && model.folderArticles.first?.id == direct.id)
            #expect(model.selection.search.generation == request)
            model.toggleFolderPreview(seed.child, in: seed.root, shelf: shelf)
            model.openFolderArticle(child, preview: preview)
            #expect(model.browsing && model.activeReader == nil && model.editorTabs.isEmpty)
        }
    }

    @Test("跨目录后退恢复子预览的原文，返回目录仍只列出父目录文章")
    func restorePreviewReader() async throws {
        try await isolated { model, seed, direct in
            let shelf = try #require(model.scopedShelf)
            let index = try #require(model.scopedIndex)
            model.toggleFolderPreview(seed.child, in: seed.root, shelf: shelf)
            let preview = try #require(model.folderPreview)
            let child = try #require(preview.articles(in: shelf, index: index).first)
            model.readFolderArticle(child, preview: preview)
            let reader = try #require(model.trailStop)
            model.browseTrail.record(reader)
            model.openFolder(.folder(direct.id.library, seed.child))
            try await settle(model)
            let destination = try #require(model.trailStop)
            model.browseTrail.record(destination)
            model.travel(.back)
            try await settle(model)
            #expect(model.scope == seed.root && model.trailStop == reader && model.activeReader?.id == child.id)
            model.returnToLibrary()
            #expect(model.browsing && model.folderArticles.map(\.id) == [direct.id] && model.editorTabs.isEmpty)
        }
    }

    @Test("键盘选择下一篇仍在原目录阅读，沿用当前结果")
    func keyboardSelection() async throws {
        try await isolated(sibling: true) { model, seed, _ in
            let request = model.selection.search.generation
            let first = try #require(model.results.first)
            let next = try #require(model.results.last)
            try #require(first.id != next.id)
            model.choose(first.id)
            #expect(model.selection.article?.id == first.id)
            model.chooseOffset(TabPolicy.next)
            #expect(model.activeReader?.id == next.id && model.selection.article?.id == next.id)
            #expect(model.scope == seed.root && model.editorTabs.isEmpty && model.selection.search.generation == request)
        }
    }

    @Test("从快捷方式直接编辑不换目录，移除快捷方式后旧按钮失效")
    func folderShortcut() async throws {
        try await isolated { model, seed, direct in
            let link = FolderShortcut(entry: direct.id, folder: seed.child)
            model.update { $0.shortcuts = [link] }
            let folder = Scope.folder(direct.id.library, seed.child)
            model.openFolder(folder)
            try await settle(model)
            let request = model.selection.search.generation
            let rows = model.folderArticles.map(\.id)
            try #require(!rows.contains(direct.id))
            model.openFolderShortcut(direct, folder: seed.child, opening: .foreground)
            #expect(model.scope == folder && model.libraryEditor?.key == direct.id && model.selected?.id == direct.id)
            #expect(model.visibleEditorTabs.isEmpty && model.visibleTabSelection == nil && model.panel == nil)
            model.returnToLibrary()
            #expect(model.browsing && model.scope == folder && model.folderArticles.map(\.id) == rows)
            #expect(model.selection.search.generation == request)
            model.update { $0.shortcuts?.remove(link) }
            model.openFolderShortcut(direct, folder: seed.child, opening: .foreground)
            #expect(model.browsing && model.activeReader == nil && model.editorTabs.isEmpty)
        }
    }

    @Test("关闭原位编辑器不选中相邻后台标签，也不消费它的首次访问")
    func leaveBackgroundAlone() async throws {
        try await isolated { model, seed, direct in
            let shelf = try #require(model.scopedShelf)
            let index = try #require(model.scopedIndex)
            model.toggleFolderPreview(seed.child, in: seed.root, shelf: shelf)
            let preview = try #require(model.folderPreview)
            let child = try #require(preview.articles(in: shelf, index: index).first)
            model.openFolderArticle(child, preview: preview, opening: .background)
            let neighbor = try #require(model.editor(for: child.id))
            model.openFolderArticle(direct)
            try #require(model.libraryEditor?.key == direct.id)
            #expect(model.visibleEditorTabs.map(\.id) == [neighbor.id] && model.visibleTabSelection == nil)
            model.endArticleEditing()
            #expect(model.activeEditorID == nil && model.activeReader?.id == direct.id)
            #expect(model.editorTabs.map(\.id) == [neighbor.id])
            #expect(model.tabState.pendingVisits == [neighbor.id])
            #expect(model.local.visits?.contains(where: { $0.key == child.id }) != true)
        }
    }

    @Test("单击已在后台打开的文章复用原会话，首次访问只记录一次")
    func visitBackgroundOnce() async throws {
        try await isolated { model, _, entry in
            model.openFolderArticle(entry, opening: .background)
            let writer = try #require(model.visibleEditorTabs.first)
            try #require(model.tabState.pendingVisits == [writer.id] && model.recentVisits.isEmpty)
            model.openFolderArticle(entry)
            #expect(model.libraryEditor === writer && model.visibleTabSelection == nil)
            #expect(model.tabState.pendingVisits.isEmpty && model.local.last == entry.id)
            model.returnToLibrary()
            #expect(model.browsing && model.editorTabs.map(\.id) == [writer.id])
            model.activateEditor(writer.id)
            #expect(model.recentVisits.map(\.key) == [entry.id] && model.recentVisits.map(\.count) == [Sample.firstVisit])
        }
    }

    @Test("单击已有写作标签的文章直接复用原会话，保留未保存文字")
    func existingWriter() async throws {
        try await isolated { model, _, entry in
            model.edit(entry)
            let writer = try #require(model.activeEditor)
            writer.input.body = Sample.revised
            model.activateEditor(nil)
            let order = model.tabState.orderVersion
            model.openFolderArticle(entry)
            #expect(model.visibleTabSelection == nil && model.panel == nil && model.selected?.id == entry.id)
            #expect(model.tabState.orderVersion == order && model.editorTabs.map(\.id) == [writer.id])
            #expect(model.libraryEditor === writer && writer.input.body == Sample.revised)
            model.endArticleEditing()
            #expect(model.libraryEditor == nil && model.activeReader?.id == entry.id)
            #expect(model.visibleEditorTabs.map(\.id) == [writer.id] && writer.input.body == Sample.revised)
            model.activateEditor(writer.id)
            let discarded = await writer.finish(.discard)
            #expect(discarded)
        }
    }

    @Test("原位编辑有改动时先确认，取消关闭后仍能保存到同一篇原文")
    func writeInPlace() async throws {
        try await isolated { model, seed, entry in
            model.openFolderArticle(entry)
            let editor = try #require(model.libraryEditor)
            #expect(editor.key == entry.id && model.visibleEditorTabs.isEmpty)
            editor.input.body = Sample.revised
            model.endArticleEditing()
            #expect(model.closingEditor === editor && model.libraryEditor === editor)
            model.closingEditor = nil
            #expect(editor.input.body == Sample.revised && editor.needsDecision)
            let saved = await editor.finish(.save)
            try #require(saved)
            try await settle(model)
            model.endArticleEditing()
            #expect(model.activeEditorID == nil && model.editorTabs.isEmpty)
            #expect(model.activeReader?.id == entry.id && model.selected?.doc.body == Sample.revised)
            #expect(model.scope == seed.root && model.surface == .home)
            model.returnToLibrary()
            #expect(model.browsing && model.folderArticles.first?.doc.body == Sample.revised)
            model.openFolderArticle(entry)
            #expect(model.browsing && model.activeReader == nil && model.editorTabs.isEmpty)
        }
    }

    @Test("返回目录先取消再放弃，释放临时编辑器并直接显示原目录")
    func discardToDirectory() async throws {
        try await isolated { model, seed, entry in
            model.openFolderArticle(entry)
            let editor = try #require(model.libraryEditor)
            editor.input.body = Sample.revised
            model.showDirectory()
            try #require(model.closingEditor === editor)
            model.closingEditor = nil
            #expect(!model.browsing && model.libraryEditor === editor && editor.input.body == Sample.revised)
            model.showDirectory()
            try #require(model.closingEditor === editor)
            let discarded = await editor.finish(.discard)
            #expect(discarded && model.browsing && model.scope == seed.root && model.activeReader == nil)
            #expect(model.editorTabs.isEmpty && model.folderArticles.first?.doc.body == Sample.body)
        }
    }

    @Test("未修改的临时编辑器不会在恢复写作标签时出现")
    func omitTemporaryWriter() async throws {
        try await isolated { model, _, entry in
            model.openFolderArticle(entry)
            try #require(model.libraryEditor != nil && model.visibleEditorTabs.isEmpty && model.local.restoresEditors)
            model.rememberEditorTabs()
            model.endArticleEditing()
            model.restoreEditorTabs()
            #expect(model.editorTabs.isEmpty && model.activeReader?.id == entry.id)
        }
    }

    @Test("单击已有草稿的文章仅在原文提示，主动核对并恢复后原位编辑")
    func resumeInlineDraft() async throws {
        try await isolated { model, _, entry in
            model.readFolderArticle(entry)
            model.editCurrentArticle(entry)
            let session = try #require(model.libraryEditor)
            session.input.body = Sample.revised
            model.changeSidebarQuery(Sample.title)
            #expect(model.query.isEmpty && model.closingEditor === session)
            model.closingEditor = nil
            model.endArticleEditing()
            let staged = await session.finish(.keep)
            try #require(staged && model.activeReader?.id == entry.id)
            let record = try #require(model.drafts?.items.first)
            model.returnToLibrary()
            try #require(model.browsing && model.editorTabs.isEmpty)
            model.openFolderArticle(entry)
            try #require(model.panel == nil && model.activeReader?.id == entry.id && model.hasArticleDraft(entry.id))
            #expect(model.activeReader?.doc.body == Sample.body && model.editorTabs.isEmpty)
            model.editCurrentArticle(entry)
            guard case .drafts(let key) = model.panel else {
                Issue.record("未打开当前文章的草稿箱")
                return
            }
            try #require(key == entry.id && model.selected?.id == entry.id && model.editorTabs.isEmpty)
            try await model.continueDraft(record)
            let resumed = try #require(model.libraryEditor)
            #expect(resumed.key == entry.id && model.panel == nil && model.visibleTabSelection == nil)
            #expect(model.visibleEditorTabs.isEmpty && resumed.input.body == Sample.revised)
            model.endArticleEditing()
            let discarded = await resumed.finish(.discard)
            #expect(discarded && model.activeReader?.id == entry.id && model.editorTabs.isEmpty)
        }
    }

    @Test("明确后台打开仍建标签，同标识的只读库普通阅读不误用可写会话")
    func backgroundAndReadOnly() async throws {
        try await isolated(shared: true) { model, seed, entry in
            model.openFolderArticle(entry, opening: .background)
            let background = try #require(model.visibleEditorTabs.first)
            #expect(model.browsing && model.activeEditorID == nil && background.key == entry.id)
            let other = try #require(seed.shared)
            model.openFolder(other)
            try await settle(model)
            let shared = try #require(model.folderArticles.first)
            try #require(shared.mode == .readOnly && shared.id.document == entry.id.document && shared.id != entry.id)
            model.openFolderArticle(entry)
            #expect(model.browsing && model.activeReader == nil)
            model.openFolderArticle(shared)
            #expect(model.activeReader?.id == shared.id && model.activeEditorID == nil)
            model.editCurrentArticle(shared)
            #expect(model.libraryEditor == nil && model.activeEditorID == nil)
            #expect(model.visibleEditorTabs.map(\.id) == [background.id])
            #expect(model.editor(for: shared.id) == nil && !background.hasEdits)
        }
    }
}
