import Foundation
import IsleCore
import IsleStorage
import Observation
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("工作区切库与搜索", .timeLimit(.minutes(1)))
struct WorkspaceSelectionTests {
    private enum Sample {
        static let permissions = 0o700
        static let original = Document(title: "同名笔记", body: "compiler")
        static let other = Document(title: "另一份笔记", body: "debugger")
        static let timeout = Duration.seconds(10)
        static let interval = Duration.milliseconds(5)
    }

    @MainActor
    private struct Fixture {
        let left: Library
        let right: Library
        let model: Workspace
        var first: EntryKey { .init(library: left.id, document: Sample.original.id) }
        var second: EntryKey { .init(library: left.id, document: Sample.other.id) }
        var counterpart: EntryKey { .init(library: right.id, document: Sample.original.id) }

        init(home: URL) throws {
            let files = WorkspaceFiles(home: home)
            let seed = try LibraryStore.create(at: files.myLibrary, name: "本地", hierarchical: true)
            left = try LibraryStore.save(Sample.other, in: LibraryStore.save(Sample.original, in: seed))
            let root = home.appending(path: "外部", directoryHint: .isDirectory)
            let mounted = try LibraryStore.create(at: root, name: root.lastPathComponent, hierarchical: true)
            right = try LibraryStore.save(Sample.original, in: mounted)
            var state = LocalState()
            state.examples = false
            try state.register(.init(library: right, mode: .editor))
            try state.save(to: files.settings)
            model = Workspace(files: files)
        }

        func settled() async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: Sample.timeout)
            while model.inProgress || model.busySearching || model.recognition.busy || model.indexStatus == .working {
                try #require(clock.now < deadline)
                try await Task.sleep(for: Sample.interval)
            }
            try #require(model.errorMessage == nil)
            try #require(model.recognition.issue == nil)
            try #require(model.indexStatus == .ready)
        }
    }

    private func isolated(_ test: (Fixture) async throws -> Void) async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: Sample.permissions])
        defer { try? fs.removeItem(at: home) }
        let f = try Fixture(home: home)
        f.model.refresh()
        try await f.settled()
        try #require(Set(f.model.shelves.map(\.id)) == [f.left.id, f.right.id])
        let mounted = try #require(f.model.shelves.first { $0.id == f.right.id })
        try #require(mounted.mode == .editor)
        try #require(mounted.library.root == f.right.root)
        try #require(mounted.library.revision == f.right.revision)
        f.model.setScope(.library(f.left.id))
        try await f.settled()
        try await test(f)
    }

    @Test("后台标签仍在编辑时，设置不能把来源库改成只读")
    func permissionChangePreservesOpenEditor() async throws {
        try await isolated { f in
            let model = f.model
            let mount = try #require(model.local.mounts.first { $0.id == f.right.id })
            let tab = EditorSession(library: f.right, document: Sample.original, files: [])
            model.tabState.open(tab)
            model.tabState.select(nil)
            let bytes = try Data(contentsOf: model.files.settings)
            #expect(throws: (any Error).self) { try model.toggleWrite(mount) }
            #expect(model.local.mounts.contains(mount))
            #expect(model.shelves.first(where: { $0.id == f.right.id })?.mode == .editor)
            #expect(!tab.sourceChanged)
            #expect(try Data(contentsOf: model.files.settings) == bytes)
        }
    }

    @Test("切库立即清空旧行与多选，取消回车，索引保留两库同 ID 的笔记")
    func switchLibrary() async throws {
        try await isolated { f in
            let model = f.model
            #expect(Set(model.results.map(\.id)) == [f.first, f.second])
            model.query = Sample.original.body
            try #require(model.submitSearch())
            model.checked = [f.first]
            model.setScope(.library(f.right.id), text: Sample.original.body)
            #expect(model.results.isEmpty && model.checked.isEmpty)
            model.choose(f.first)
            try await f.settled()
            #expect(model.results.map(\.id) == [f.counterpart])
            #expect(model.browsing && model.local.last == nil)
            model.setScope(.all, text: Sample.original.body)
            try await f.settled()
            #expect(Set(model.results.map(\.id)) == [f.first, f.counterpart])
        }
    }

    @Test("搜索中切换到编辑标签再切回，旧回车不能打开文档")
    func switchEditor() async throws {
        try await isolated { f in
            let model = f.model
            model.query = Sample.other.body
            try #require(model.submitSearch())
            let tab = EditorSession(library: f.left, document: Sample.original, files: [])
            model.tabState.open(tab)
            #expect(!model.submitSearch())
            model.tabState.select(nil)
            model.recognitionDidChange()
            try await f.settled()
            #expect(model.results.map(\.id) == [f.second])
            #expect(model.browsing && model.local.last == nil)
            #expect(model.editorTabs.map(\.id) == [tab.id])
        }
    }

    @Test("另一库保存时保留原库多选和主题命令，历史只写入保存目标")
    func saveAcrossLibraries() async throws {
        try await isolated { f in
            let model = f.model
            model.setScope(.all)
            try await f.settled()
            model.checked = [f.first, f.second]
            try #require(model.canOpenTopic)
            let tab = EditorSession(library: f.right, document: Sample.original, files: [])
            model.tabState.open(tab)
            var edited = Sample.original
            edited.body = Sample.other.body
            try await model.save(edited, in: f.right, files: [], editor: tab)
            #expect(model.checked == [f.first, f.second])
            #expect(model.results.contains { $0.id == f.first })
            model.activateEditor(nil)
            try await f.settled()
            #expect(model.canOpenTopic)
            #expect(model.results.first { $0.id == f.counterpart }?.doc.body == edited.body)
            #expect(model.results.first { $0.id == f.first }?.doc.body == Sample.original.body)
            let history = try DocumentHistory.list(f.counterpart, at: model.files.home)
            #expect(history.records.count == 1)
            #expect(try DocumentHistory.list(f.first, at: model.files.home).records.isEmpty)
        }
    }

    @Test("已访问的编辑标签互切，菜单能观察目标变化，回到知识库恢复阅读目标")
    func commandObservation() async throws {
        try await isolated { f in
            let model = f.model
            model.choose(f.first)
            let a = EditorSession(library: f.left, document: Sample.original, files: [])
            let b = EditorSession(library: f.right, document: Sample.original, files: [])
            model.tabState.open(a)
            model.tabState.open(b)
            let changed = OSAllocatedUnfairLock(initialState: false)
            let target = withObservationTracking {
                model.commandLibrary?.id
            } onChange: {
                changed.withLock { $0 = true }
            }
            #expect(target == f.right.id)
            model.activateEditor(a.id)
            #expect(changed.withLock { $0 })
            #expect(model.commandLibrary?.id == f.left.id)
            #expect(model.activeReader == nil)
            model.activateEditor(nil)
            #expect(model.activeReader?.id == f.first)
        }
    }

    @Test("无效查询结束等待并丢弃回车，修正后不会自动打开")
    func rejectAndRecover() async throws {
        try await isolated { f in
            let model = f.model
            model.setScope(.library(f.left.id), text: String(repeating: "x", count: Policy.maxQuery + 1))
            try #require(model.submitSearch())
            try await f.settled()
            #expect(model.results.isEmpty && model.current == nil && model.queryIssue != nil)
            #expect(!model.submitSearch())
            model.setScope(.library(f.left.id), text: Sample.other.body)
            try await f.settled()
            #expect(model.browsing && model.local.last == nil && model.queryIssue == nil)
            #expect(model.results.map(\.id) == [f.second])
        }
    }

    @Test("OCR 连续刷新只消费本次搜索的回车，写入隔离目录")
    func returnDuringRecognition() async throws {
        try await isolated { f in
            let model = f.model
            model.query = Sample.other.body
            try #require(model.submitSearch())
            model.recognitionDidChange()
            model.recognitionDidChange()
            try await f.settled()
            #expect(!model.browsing && model.current == f.second)
            let state = try LocalState.read(from: model.files.settings)
            #expect(state.last == f.second)
            #expect(state.visits?.count == 1)
            #expect(!model.selection.search.requestSubmit())
        }
    }

    @Test("历史恢复途中 OCR 更新，原文已不匹配时回列表，不读第一篇")
    func historyRecovery() async throws {
        try await isolated { f in
            let model = f.model
            let page = BrowsePage(scope: .library(f.left.id), surface: .directory, query: Sample.other.body,
                                  filters: .init(), recent: nil, reader: f.first, root: f.left.root,
                                  access: .local, focus: true)
            model.restoreBrowser(page)
            model.recognitionDidChange()
            #expect(model.selection.search.pendingIntent?.restoring == page)
            try await f.settled()
            #expect(model.results.map(\.id) == [f.second])
            #expect(model.browsing && !model.focus)
            #expect(model.local.last == nil)
        }
    }
}
