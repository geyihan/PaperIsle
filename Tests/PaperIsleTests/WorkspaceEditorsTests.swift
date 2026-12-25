import Foundation
import IsleCore
import Observation
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("工作区编辑状态", .timeLimit(.minutes(1)))
struct WorkspaceEditorsTests {
    private enum Sample {
        static let library = "临时知识库", title = "同名笔记"
        static let first = "第一份草稿", second = "第二份草稿"
        static let composed = "\u{00E9}", decomposed = "e\u{0301}"
        static let updated = Date(timeIntervalSinceReferenceDate: 1)
    }

    @MainActor
    private struct Fixture {
        let home: URL
        let editors = WorkspaceEditors()
        let library: Library

        init(home: URL) throws {
            self.home = home
            library = Library(id: UUID(), name: Sample.library, revision: UUID(),
                              root: home.appending(path: Sample.library), documents: [])
            editors.drafts = try DraftStore.load(home: home)
        }

        func open() -> EditorSession {
            let document = Document(title: Sample.title, body: "")
            let session = EditorSession(library: library, document: document, files: [])
            editors.tabState.open(session)
            return session
        }

        func record(_ tab: EditorSession, body: String) throws -> DraftRecord {
            var input = tab.input
            input.body = body
            return try input.draft(id: tab.id, library: library, original: tab.original,
                                   existing: tab.existing, updated: Sample.updated)
        }
    }

    private func isolated(_ run: (Fixture) async throws -> Void) async throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        try await run(Fixture(home: home))
    }

    @Test("两个同名标签并发暂存后，内存与磁盘都保留两份草稿，活动标签不变")
    func concurrentWrites() async throws {
        try await isolated { f in
            let editors = f.editors
            let a = try f.record(f.open(), body: Sample.first)
            let b = try f.record(f.open(), body: Sample.second)
            async let first: Void = editors.replaceDraft(nil, with: a)
            async let second: Void = editors.replaceDraft(nil, with: b)
            _ = try await (first, second)

            let items = try #require(editors.drafts?.items)
            #expect(Set(items.map(\.id)) == Set([a.id, b.id]))
            #expect(items.contains(a) && items.contains(b))
            #expect(try DraftStore.load(home: f.home).items == items)
            #expect(editors.tabState.selection == b.id)
            #expect(!editors.draftWrites.busy)
        }
    }

    @Test("同一标签同一时间的正文规范等价但字节不同，旧凭据不能删除草稿")
    func exactSnapshotForRemoval() async throws {
        try await isolated { f in
            let tab = f.open()
            let stored = try f.record(tab, body: Sample.decomposed)
            let stale = try f.record(tab, body: Sample.composed)
            #expect(stored.body == stale.body)
            #expect(!stored.body.utf8.elementsEqual(stale.body.utf8))
            try await f.editors.replaceDraft(nil, with: stored)
            await #expect(throws: Problem.self) { try await f.editors.replaceDraft(stale, with: nil) }

            let memory = try #require(f.editors.drafts?.items.first)
            let disk = try #require(try DraftStore.load(home: f.home).items.first)
            #expect(memory.body.utf8.elementsEqual(stored.body.utf8))
            #expect(disk.body.utf8.elementsEqual(stored.body.utf8))
            #expect(!f.editors.draftWrites.busy)
            try await f.editors.replaceDraft(stored, with: nil)
            #expect(try DraftStore.load(home: f.home).items.isEmpty)
        }
    }

    @Test("其他写入者更新草稿箱后，失败的清理保留原内存快照和磁盘新增记录")
    func failedWrite() async throws {
        try await isolated { f in
            let a = try f.record(f.open(), body: Sample.first)
            let b = try f.record(f.open(), body: Sample.second)
            try await f.editors.replaceDraft(nil, with: a)
            let external = try DraftStore.load(home: f.home).saving(b)
            await #expect(throws: Problem.self) { try await f.editors.replaceDraft(a, with: nil) }
            #expect(f.editors.drafts?.items == [a])
            #expect(try DraftStore.load(home: f.home).items == external.items)
            #expect(!f.editors.draftWrites.busy)
        }
    }

    @Test("两库含同一文档标识，移除其中一库只使对应标签失效，未保存输入仍保留")
    func checksLibraryIdentity() async throws {
        try await isolated { f in
            let doc = Document(title: Sample.title, body: Sample.first)
            func library() -> Library {
                let id = UUID()
                return Library(id: id, name: Sample.library, revision: UUID(),
                               root: f.home.appending(path: id.uuidString), documents: [doc])
            }
            let left = library(), right = library()
            let a = EditorSession(library: left, document: doc, files: [])
            let b = EditorSession(library: right, document: doc, files: [])
            a.input.body = Sample.second
            f.editors.tabState.open(a)
            f.editors.tabState.open(b)
            f.editors.checkSources(in: [Shelf(library: right, mode: .local)])
            #expect(a.sourceChanged && !b.sourceChanged)
            #expect(a.input.body == Sample.second)
            #expect(f.editors.tabState.active === b)
            f.editors.checkSources(in: [Shelf(library: right, mode: .local), Shelf(library: left, mode: .local)])
            #expect(!a.sourceChanged && !b.sourceChanged)
            #expect(a.input.body == Sample.second)
        }
    }

    @Test("仅观察活动标签时，草稿写入不会触发重新选择，切换标签会通知")
    func observesTabsSeparately() async throws {
        try await isolated { f in
            let record = try f.record(f.open(), body: Sample.first)
            let changed = OSAllocatedUnfairLock(initialState: false)
            let selection = withObservationTracking {
                f.editors.tabState.selection
            } onChange: {
                changed.withLock { $0 = true }
            }
            #expect(selection == record.id)
            try await f.editors.replaceDraft(nil, with: record)
            #expect(!changed.withLock { $0 })
            f.editors.tabState.select(nil)
            #expect(changed.withLock { $0 })
        }
    }
}
