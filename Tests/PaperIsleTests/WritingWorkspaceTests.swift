import Foundation
import AppKit
import Combine
import SwiftUI
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("写作目录与全部保存", .timeLimit(.minutes(1)))
struct WritingWorkspaceTests {
    private enum Sample {
        static let title = "同名文章", initial = "保存前的原文", unsaved = "只有标签内可见"
        static let temporaryTitle = "暂存时的中间标题"
        static let composed = "正文 \u{e9}", decomposed = "正文 e\u{301}"
        static let wait: Duration = .seconds(15), step: Duration = .milliseconds(25)
        static let permissions = 0o700
    }

    enum LateInput: CaseIterable, Sendable { case body, composition }

    @MainActor
    private struct Fixture {
        let model: Workspace
        let first: Shelf
        let second: Shelf
        let readOnly: Shelf
        let parent = LibraryFolder(name: "上层")
        let child: LibraryFolder
        let doc = Document(title: Sample.title, body: Sample.initial)

        init(home: URL) throws {
            let files = WorkspaceFiles(home: home)
            child = LibraryFolder(name: "下层", parentID: parent.id)
            func create(_ name: String) throws -> Library {
                let root = home.appending(path: name, directoryHint: .isDirectory)
                return try LibraryStore.create(at: root, name: name)
            }
            first = Shelf(library: try LibraryStore.save(doc, in: create("甲")), mode: .editor)
            let root = try LibraryStore.organize(.create(parent), in: create("乙"))
            let nested = try LibraryStore.organize(.create(child), in: root)
            second = Shelf(library: try LibraryStore.save(doc, in: nested), mode: .editor)
            readOnly = Shelf(library: try LibraryStore.save(doc, in: create("只读")), mode: .readOnly)
            var state = LocalState()
            state.examples = false
            for shelf in [first, second, readOnly] { try state.register(shelf) }
            try state.save(to: files.settings)
            model = Workspace(files: files)
        }

        func wait() async throws {
            let deadline = ContinuousClock.now + Sample.wait
            while model.inProgress || model.busySearching || model.indexStatus != .ready {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: Sample.step)
            }
        }

        func open(_ shelf: Shelf) throws -> EditorSession {
            model.openWritingTarget(.note(shelf.mount, doc.id))
            let tab = try #require(model.activeEditor)
            try #require(tab.key == EntryKey(library: shelf.id, document: doc.id))
            return tab
        }
    }

    private func isolated(_ run: (Fixture) async throws -> Void) async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: Sample.permissions])
        defer { try? fm.removeItem(at: home) }
        let f = try Fixture(home: home)
        defer { f.model.markdownMonitor.synchronize([]) }
        f.model.refresh()
        try await f.wait()
        try #require(f.model.shelves.contains { $0.id == f.second.id })
        let saved = try #require(f.first.library.documents.first)
        f.model.openEditor(f.first.library, saved, [])
        try #require(f.model.activeEditor?.key.library == f.first.id)
        try await run(f)
        try await f.wait()
    }

    @Test("后一个标签暂存时前一个标签又收到输入，取消退出且再次暂存保留准确正文", arguments: LateInput.allCases)
    func lateInputCancelsExit(_ change: LateInput) async throws {
        try await isolated { fixture in
            let model = fixture.model
            let first = try #require(model.activeEditor)
            let markdown = MarkdownSession()
            let view = MarkdownTextView()
            first.markdown = markdown
            markdown.view = view
            defer { withExtendedLifetime((markdown, view)) {} }
            first.input.body = Sample.composed
            try await first.stageForExit()
            let second = try fixture.open(fixture.second)
            second.input.body = Sample.unsaved
            let ids = model.editorTabs.map(\.id)
            let previous = model.local.writingTabs
            // The second checkpoint publishes synchronously after the first
            // one has finished. No timer, polling or real window is needed.
            let observer = second.$draftStatus.first { $0 == WritingPolicy.saved }.sink { _ in
                #expect(model.leavingEditors)
                switch change {
                case .body: first.input.body = Sample.decomposed
                case .composition: view.updatingMark = true
                }
            }
            defer { observer.cancel() }
            let staged = await model.stageEditorTabs()
            #expect(!staged && !model.leavingEditors)
            #expect(model.editorTabs.map(\.id) == ids && model.local.writingTabs == previous)
            #expect(second.restorationDraft?.body == Sample.unsaved)
            let expected = change == .body ? Sample.decomposed : Sample.composed
            #expect(first.input.body.utf8.elementsEqual(expected.utf8))
            #expect(first.pendingInput == (change == .composition))
            view.updatingMark = false
            try #require(await model.stageEditorTabs())
            let saved = try #require(first.restorationDraft)
            #expect(saved.body.utf8.elementsEqual(expected.utf8))
            try await model.verifyEditorDrafts([saved, try #require(second.restorationDraft)])
        }
    }

    @Test("关闭过程中标题改动后又还原，不能用中间标题的草稿退出")
    func intermediateTitleCancelsExit() async throws {
        try await isolated { fixture in
            let model = fixture.model
            let first = try #require(model.activeEditor)
            let middle = try fixture.open(fixture.second)
            model.openWritingTarget(.place(fixture.second.mount, fixture.child.id))
            let last = try #require(model.activeEditor)
            for tab in [first, middle, last] {
                tab.input.body = Sample.unsaved
                try await tab.stageForExit()
            }
            let reader = try fixture.open(fixture.readOnly)
            let ids = model.editorTabs.map(\.id)
            let previous = model.local.writingTabs
            let start = middle.input
            // Use synchronous checkpoint notifications on adjacent tabs to bracket
            // the middle write without changing its body or relying on a timer.
            let change = first.$draftStatus.dropFirst().first { $0 == WritingPolicy.saved }.sink { _ in
                middle.input.title = Sample.temporaryTitle
            }
            let restore = last.$draftStatus.dropFirst().first { $0 == WritingPolicy.saved }.sink { _ in
                #expect(middle.restorationDraft?.title == Sample.temporaryTitle)
                middle.input.title = start.title
            }
            defer { change.cancel(); restore.cancel() }
            let staged = await model.stageEditorTabs()
            #expect(!staged && !model.leavingEditors)
            #expect(middle.input == start && model.activeEditor === reader)
            #expect(model.editorTabs.map(\.id) == ids && model.local.writingTabs == previous)
            try #require(await model.stageEditorTabs())
            let saved = try #require(middle.restorationDraft)
            #expect(saved.title == start.title && saved.body == start.body)
            #expect(reader.isReadOnly && reader.restorationDraft == nil)
            try await model.verifyEditorDrafts([saved])
        }
    }

    @Test("临时目录选择当前文章即收起，输入法组词时不切换或关闭")
    func transientDirectory() async throws {
        try await isolated { fixture in
            let model = fixture.model
            let tab = try #require(model.activeEditor)
            model.editors.directoryFits = false
            model.toggleWritingDirectory()
            #expect(model.editors.directoryPopover && !model.editors.showsWritingSidebar)
            let markdown = MarkdownSession()
            let view = MarkdownTextView()
            tab.markdown = markdown
            markdown.view = view
            view.updatingMark = true
            model.openWritingTarget(.tab(tab.id))
            #expect(model.editors.directoryPopover)
            view.updatingMark = false
            model.openWritingTarget(.tab(tab.id))
            #expect(!model.editors.directoryPopover)
            #expect(model.activeEditor === tab)
            model.editors.directoryFits = true
            model.toggleWritingDirectory()
            #expect(model.editors.showsWritingSidebar && !model.editors.directoryPopover)
            model.openWritingTarget(.tab(tab.id))
            #expect(model.editors.showsWritingSidebar)
        }
    }

    @Test("拖入图片按落点插入，修改显示宽度可撤销，保存重开仍只有一份原图")
    func droppedImage() async throws {
        try await isolated { f in
            let tab = try #require(f.model.activeEditor)
            let view = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 560, height: 380))
            let session = MarkdownSession()
            tab.markdown = session
            session.view = view
            session.wikiWorkspace = f.model
            view.isRichText = false
            view.allowsUndo = true
            view.delegate = session
            let binding = Binding(get: { tab.input.body }, set: { tab.input.body = $0 })
            session.update(binding: binding, active: true, theme: .standard, live: true)
            view.setSelectedRange(NSRange(location: .zero, length: .zero))
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 12,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: .zero, bitsPerPixel: .zero))
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            board.setData(png, forType: .png)
            let point = Sample.initial.utf16.count
            try #require(session.pasteImage(from: board, at: point))
            let raw = tab.input.body
            let image = try #require(tab.input.pasted.first)
            #expect(raw.hasPrefix(Sample.initial + ImagePaste.gap))
            var doc = tab.original
            doc.body = raw
            let request = PictureRequest(doc, in: f.first.library, pasted: [image])
            view.pictures = await PictureSet.load(request, in: f.first.library, pasted: [image])
            session.update(binding: binding, active: true, theme: .standard, live: true)
            let picture = try #require(view.typography.pictures.first)
            let frame = NSRect(x: 0, y: 0, width: 200, height: 120)
            var drag = PictureDrag(revision: session.writingRevision, range: picture.range,
                                   frame: frame, start: NSPoint(x: frame.maxX, y: frame.maxY))
            drag.update(at: NSPoint(x: 320, y: frame.maxY), in: view)
            #expect(tab.input.body == raw)
            session.finishPictureDrag(drag)
            drag.update(at: NSPoint(x: 480, y: frame.maxY), in: view)
            session.finishPictureDrag(drag) // stale mouse-up must not change the applied width
            #expect(tab.input.body.contains(NoteImage.title(width: 320)))
            view.performHistory(redo: false)
            #expect(tab.input.body == raw)
            view.performHistory(redo: true)
            let resized = tab.input.body
            #expect(resized.contains(NoteImage.title(width: 320)))
            try #require(await tab.finish(.save))
            let saved = try LibraryStore.load(at: f.first.library.root)
            #expect(saved.documents.first?.body == resized)
            #expect(saved.documents.first?.sources.map(\.digest) == [image.digest])
        }
    }

    @Test("目录只展开指定库的分支，在深层新建保留当前写作并拒绝已失效的挂载与只读位置")
    func treeAndNewNote() async throws {
        try await isolated { f in
            let model = f.model
            let current = try #require(model.activeEditor)
            current.input.body = Sample.unsaved
            let root = Scope.library(f.second.id)
            let child = WritingTarget.place(f.second.mount, f.child.id)
            #expect(!model.writingTree(expanded: [root]).contains { $0.id == child })
            let tree = model.writingTree(expanded: [root, .folder(f.second.id, f.parent.id)])
            #expect(tree.contains { $0.id == child && $0.level == 2 })
            var stale = f.second.mount
            stale.mode = .readOnly
            model.openWritingTarget(.place(stale, f.child.id))
            model.openWritingTarget(.place(f.readOnly.mount, nil))
            model.openWritingTarget(.place(f.first.mount, f.child.id))
            #expect(model.activeEditor === current)
            model.openWritingTarget(child)
            let added = try #require(model.activeEditor)
            #expect(added.key.library == f.second.id)
            #expect(added.input.folderID == f.child.id)
            #expect(current.input.body == Sample.unsaved)
            model.openWritingTarget(.tab(current.id))
            #expect(model.activeEditor === current)
            try await current.stageForExit()
        }
    }

    @Test("未暂存输入优先，关闭后的本机草稿可全文查找并恢复，同标识的其他库互不覆盖")
    func searchAndRecover() async throws {
        try await isolated { f in
            let model = f.model
            let first = try #require(model.activeEditor)
            first.input.title = "改名中的标签"
            first.input.body = Sample.unsaved
            let active = WritingIndex(model)
            #expect(active.find("改名中")?.map(\.id) == [.tab(first.id)])
            #expect(active.find(Sample.unsaved)?.map(\.id) == [.tab(first.id)])
            let matches = try #require(active.find(Sample.initial))
            #expect(Set(matches.map(\.id)) == [.note(f.second.mount, f.doc.id), .note(f.readOnly.mount, f.doc.id)])
            _ = try f.open(f.second)
            try #require(await first.finish(.keep))
            let draft = try #require(WritingIndex(model).find(Sample.unsaved)?.first)
            #expect(draft.id == .draft(first.id))
            model.openWritingTarget(draft.id)
            let restored = try #require(model.activeEditor)
            #expect(restored.id == first.id)
            #expect(restored.input.body == Sample.unsaved)
            #expect(restored.input.title == "改名中的标签")
        }
    }

    @Test("全部保存使用逐篇最新版本，跳过只读和无改动标签，未完成文档保留原输入并列明")
    func saveSeveralLibraries() async throws {
        try await isolated { f in
            let model = f.model
            let first = try #require(model.activeEditor)
            first.input.body = "甲内容"
            let other = try f.open(f.second)
            other.input.body = "乙内容"
            model.openWritingTarget(.place(f.second.mount, f.child.id))
            let added = try #require(model.activeEditor)
            added.input.title = "新文章"
            added.input.body = Sample.unsaved
            model.openWritingTarget(.place(f.first.mount, nil))
            let invalid = try #require(model.activeEditor)
            invalid.input.body = "没有标题的输入"
            let reading = try f.open(f.readOnly)
            let before = model.editorTabs.map(\.id)
            #expect(!model.editors.permitsSave(first))
            let report = try #require(await model.saveAllEditors())
            #expect(report.saved == 3)
            #expect(report.issues.map(\.id) == [invalid.id])
            #expect(model.editorTabs.map(\.id) == before)
            #expect(model.activeEditor === reading)
            #expect(model.editors.batchTarget == nil)
            #expect(invalid.input.body == "没有标题的输入")
            #expect(!first.hasEdits && !other.hasEdits && !added.hasEdits)
            let a = try LibraryStore.load(at: f.first.library.root)
            let b = try LibraryStore.load(at: f.second.library.root)
            #expect(a.documents.first?.body == "甲内容")
            #expect(b.documents.first { $0.id == f.doc.id }?.body == "乙内容")
            #expect(b.documents.contains { $0.id == added.key.document && $0.folderID == f.child.id && $0.body == Sample.unsaved })
            #expect(try LibraryStore.load(at: f.readOnly.library.root).documents.first?.body == Sample.initial)
            let again = try #require(await model.saveAllEditors())
            #expect(again.saved == .zero)
            try await invalid.stageForExit()
        }
    }

    @Test("外部提交发生在保存前，冲突标签保留输入，后续知识库仍可提交")
    func conflictDoesNotStopRemainingTabs() async throws {
        try await isolated { f in
            let model = f.model
            let prior = try #require(model.activeEditor)
            prior.input.body = Sample.unsaved
            let next = try f.open(f.second)
            next.input.body = "另一篇待保存正文"
            var changed = try #require(f.first.library.documents.first)
            changed.body = "外部改动"
            _ = try LibraryStore.save(changed, in: f.first.library)
            let report = try #require(await model.saveAllEditors())
            #expect(report.saved == 1)
            #expect(report.issues.map(\.id) == [prior.id])
            #expect(prior.input.body == Sample.unsaved)
            #expect(prior.hasEdits)
            #expect(try LibraryStore.load(at: f.first.library.root).documents.first?.body == changed.body)
            #expect(try LibraryStore.load(at: f.second.library.root).documents.first?.body == next.input.body)
            try await prior.stageForExit()
        }
    }
}
