import AppKit
import SwiftUI
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

/// Exercise the actual SwiftUI/AppKit host. Timings are diagnostic only:
/// regressions are checked by view identity, text, navigation and writer count.
@MainActor
@Suite("知识库文章与目录同页布局")
struct LibraryArticleRenderTests {
    private enum Sample {
        static let timeout = Duration.seconds(10)
        static let interval = Duration.milliseconds(10)
        static let typed = "校订"
        static let size = NSSize(width: 1120, height: 716)
        static let tabs = 4
        static let additionalRows = 16
        static let offset = FolderPageLayout.articleHeight + FolderPageLayout.gap
        static let chapters = 27
        static let sections = 8
        static let title = "章节"
        static let prose = "内容检查。核对每一段的标题、正文和示例，记录整理后的结论。"
        static let code = "\n\n```swift\nlet sample = \"preview\"\nprint(sample)\n```\n\n"
        static let body = (1...chapters).map { number in
            "## " + title + String(number) + "\n\n" + String(repeating: prose + "\n\n", count: sections) + code + code
        }.joined()
    }

    private func first<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let result = view as? T { return result }
        for child in view.subviews {
            if let match = first(type, in: child) { return match }
        }
        return nil
    }

    @Test("点开即可输入，已开标签即使停在预览也复用光标和撤销记录")
    func keyboardFocus() async throws {
        try await WorkspaceTestStartup.run { files in
            var library = try LibraryStore.create(at: files.myLibrary, name: Sample.title, hierarchical: true)
            library = try LibraryStore.save(Document(title: Sample.title, body: Sample.prose), in: library)
            var state = LocalState(examples: false)
            state.rememberBrowse(.library(library.id), surface: .home)
            try state.save(to: files.settings)
        } operation: { model, _ in
            let entry = try #require(model.folderArticles.first)
            let defaultsName = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: defaultsName))
            defer { defaults.removePersistentDomain(forName: defaultsName) }
            let host = NSHostingView(rootView: RootView(model: model).defaultAppStorage(defaults)
                .frame(width: Sample.size.width, height: Sample.size.height))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: Sample.size),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            @MainActor func ready() async throws -> MarkdownTextView {
                let deadline = ContinuousClock.now.advanced(by: Sample.timeout)
                while ContinuousClock.now < deadline {
                    host.layoutSubtreeIfNeeded()
                    if let canvas = model.libraryEditor?.markdown?.view, canvas.isEditable,
                       window.firstResponder === canvas { return canvas }
                    try await Task.sleep(for: Sample.interval)
                }
                throw FolderFocusError.missingCaret
            }
            host.layoutSubtreeIfNeeded()
            model.openFolderArticle(entry)
            let fresh = try await ready()
            #expect(model.visibleEditorTabs.isEmpty && window.attachedSheet == nil)
            #expect(fresh.window === window && first(ReadingBodyView.self, in: host) == nil)
            model.closeEditor()
            host.layoutSubtreeIfNeeded()
            try #require(model.browsing && model.editorTabs.isEmpty)

            model.openFolderArticle(entry, opening: .background)
            model.openFolderArticle(entry)
            let canvas = try await ready()
            let writer = try #require(model.libraryEditor)
            let end = NSRange(location: canvas.string.utf16.count, length: .zero)
            canvas.setSelectedRange(end)
            canvas.insertText(Sample.typed, replacementRange: end)
            let caret = canvas.selectedRange()
            let undo = try #require(canvas.undoManager)
            try #require(undo.canUndo && writer.input.body == Sample.prose + Sample.typed)
            writer.markdown?.mode = .preview
            host.layoutSubtreeIfNeeded()
            model.closeEditor()
            host.layoutSubtreeIfNeeded()
            try #require(model.browsing && model.closingEditor == nil && model.editorTabs.first === writer)
            model.openFolderArticle(entry)
            let resumed = try await ready()
            #expect(resumed === canvas && model.libraryEditor === writer && model.visibleTabSelection == nil)
            #expect(resumed.selectedRange() == caret && resumed.undoManager === undo)
            undo.undo()
            #expect(writer.input.body == Sample.prose && !writer.hasEdits)
            model.returnToLibrary()
            await model.articleVisits.flushForReload()
        }
    }

    private enum FolderFocusError: Error { case missingCaret }

    @Test("长文往返保留目录与既有文本视图，普通点按直接装载可编辑正文")
    func longDocument() async throws {
        try await WorkspaceTestStartup.run { files in
            var library = try LibraryStore.create(at: files.myLibrary, name: Sample.title, hierarchical: true)
            for n in 1...Sample.additionalRows {
                let doc = Document(title: Sample.prose + String(n), body: Sample.prose)
                library = try LibraryStore.save(doc, in: library)
            }
            for n in 1...Sample.tabs {
                let doc = Document(title: Sample.title + String(n), body: Sample.body)
                library = try LibraryStore.save(doc, in: library)
            }
            var state = LocalState(examples: false)
            state.rememberBrowse(.library(library.id), surface: .home)
            try state.save(to: files.settings)
        } operation: { model, _ in
            let entries = model.folderArticles.filter { $0.doc.title.hasPrefix(Sample.title) }
            try #require(entries.count == Sample.tabs)
            for entry in entries { model.openFolderArticle(entry, opening: .background) }
            let defaultsName = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: defaultsName))
            defer { defaults.removePersistentDomain(forName: defaultsName) }
            let host = NSHostingView(rootView: RootView(model: model).defaultAppStorage(defaults)
                .frame(width: Sample.size.width, height: Sample.size.height))
            host.setFrameSize(Sample.size)
            @MainActor func layout() {
                host.needsLayout = true
                host.layoutSubtreeIfNeeded()
            }
            layout()
            let folder = try #require(first(FolderScrollProbe.Host.self, in: host))
            let scroll = try #require(folder.enclosingScrollView)
            scroll.contentView.scroll(to: NSPoint(x: .zero, y: Sample.offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            layout()
            let offset = scroll.contentView.bounds.minY
            try #require(offset > .zero)
            let writer = try #require(model.editorTabs.first)
            let entry = try #require(entries.first)
            let generation = model.selection.search.generation
            let clock = ContinuousClock()
            let start = clock.now
            let open = clock.measure {
                model.openFolderArticle(entry)
                layout()
            }
            let canvas = try #require(first(MarkdownTextView.self, in: host))
            #expect(canvas.string.utf8.elementsEqual(entry.doc.body.utf8))
            #expect(model.libraryEditor === writer && canvas.isEditable)
            #expect(model.visibleTabSelection == nil && model.visibleEditorTabs.count == Sample.tabs)
            #expect(first(ReadingBodyView.self, in: host) == nil)
            // Long articles become editable before the async Markdown pass.
            // Verify both stages without a device-specific performance limit.
            let deadline = clock.now.advanced(by: Sample.timeout)
            while canvas.typography.plan == nil {
                try #require(clock.now < deadline)
                try await Task.sleep(for: Sample.interval)
            }
            layout()
            let formatted = start.duration(to: clock.now)
            #expect(canvas.bounds.width > .zero && canvas.isEditable)
            #expect(canvas.string.utf8.elementsEqual(entry.doc.body.utf8))
            let back = clock.measure {
                model.returnToLibrary()
                layout()
            }
            #expect(first(FolderScrollProbe.Host.self, in: host) === folder)
            #expect(folder.enclosingScrollView === scroll && scroll.contentView.bounds.minY == offset)
            #expect(first(ReadingBodyView.self, in: host) == nil)
            model.readFolderArticle(entry)
            layout()
            let reader = try #require(first(ReadingBodyView.self, in: host))
            #expect(reader.string.contains(Sample.prose) && !canvas.isEditable)
            model.editCurrentArticle(entry)
            layout()
            #expect(model.libraryEditor === writer && writer.markdown?.view === canvas && canvas.isEditable)
            model.endArticleEditing()
            layout()
            #expect(first(MarkdownTextView.self, in: host) === canvas && !canvas.isEditable)
            model.returnToLibrary()
            layout()
            #expect(model.visibleEditorTabs.count == Sample.tabs && model.selection.search.generation == generation)
            #expect(first(FolderScrollProbe.Host.self, in: host) === folder)
            #expect(folder.enclosingScrollView === scroll && scroll.contentView.bounds.minY == offset)
            // Also visit each background tab, edit and undo the model change.
            // This keeps all four native text views alive, like a working session.
            var mounted = [MarkdownTextView]()
            for tab in model.editorTabs {
                model.activateEditor(tab.id)
                layout()
                let view = try #require(tab.markdown?.view)
                let original = tab.input.body
                tab.input.body += Sample.prose
                layout()
                #expect(view.string.hasSuffix(Sample.prose))
                tab.input.body = original
                layout()
                mounted.append(view)
            }
            let writerBack = clock.measure {
                model.returnToLibrary()
                layout()
            }
            try #require(model.browsing && model.activeEditorID == nil)
            let warmOpen = clock.measure {
                model.openFolderArticle(entry)
                layout()
            }
            #expect(model.libraryEditor === writer && writer.markdown?.view === canvas && canvas.isEditable)
            #expect(first(ReadingBodyView.self, in: host) == nil)
            let warmBack = clock.measure {
                model.returnToLibrary()
                layout()
            }
            #expect(first(FolderScrollProbe.Host.self, in: host) === folder)
            #expect(folder.enclosingScrollView === scroll && scroll.contentView.bounds.minY == offset)
            #expect(model.selection.search.generation == generation && model.editorTabs.count == mounted.count)
            for (session, view) in zip(model.editorTabs, mounted) {
                #expect(session.markdown?.view === view && !view.isEditable)
                #expect(!session.hasEdits)
            }
            print("Library article host: characters=\(Sample.body.count), tabs=\(Sample.tabs), offset=\(offset), " +
                  "open=\(open), formatted=\(formatted), return=\(back), writerReturn=\(writerBack), " +
                  "warmOpen=\(warmOpen), warmReturn=\(warmBack)")
            await model.articleVisits.flushForReload()
        }
    }
}
