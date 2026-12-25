import Foundation
import IsleCore
import Testing
@testable import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("迁移前的编辑与本机授权检查", .timeLimit(.minutes(1)))
struct MigrationGateTests {
    private enum Sample {
        static let home = "本机状态", name = "待迁移", other = "其他知识库"
        static let note = "章节", text = "原文", draft = "未提交的内容"
        static let first = "甲", second = "乙", invalid = "invalid"
        static let privateMode = 0o700
        static let timeout: Duration = .seconds(20), interval: Duration = .milliseconds(20)
    }

    private struct Fixture {
        let home: URL
        let library: Library
        let note: Document
        let other: Library
        var registry: MCPAccess.Registry { MCPAccess.Registry(home: home) }

        init(_ root: URL) throws {
            func path(_ name: String) -> URL { root.appending(path: name, directoryHint: .isDirectory) }
            home = path(Sample.home)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: Sample.privateMode])
            let base = try LibraryStore.create(at: path(Sample.name), name: Sample.name)
            library = try LibraryStore.save(Document(title: Sample.note, body: Sample.text), in: base)
            note = try #require(library.documents.first)
            other = try LibraryStore.create(at: path(Sample.other), name: Sample.other)
        }

        func stageDraft() throws -> DraftStore {
            var input = EditorInput(library: library, original: note, files: [], recovered: nil, asCopy: false)
            input.body = Sample.draft
            let record = try input.draft(id: UUID(), library: library, original: note, existing: true)
            return try DraftStore.load(home: home).saving(record)
        }

        @MainActor
        func workspace(mode: AccessMode = .editor) async throws -> Workspace {
            let files = WorkspaceFiles(home: home)
            var state = LocalState()
            state.examples = false
            try state.register(Shelf(library: library, mode: mode))
            try state.register(Shelf(library: other, mode: .editor))
            try state.save(to: files.settings)
            let model = Workspace(files: files)
            model.refresh()
            let deadline = ContinuousClock.now + Sample.timeout
            while model.inProgress || model.busySearching || model.indexStatus != .ready {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: Sample.interval)
            }
            return model
        }
    }

    private func isolated(_ test: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try await test(Fixture(root))
    }

    @Test("只读挂载、过期版本与草稿阻止操作，其他库不受影响")
    func mounting() async throws {
        try await isolated { f in
            let model = try await f.workspace(mode: .readOnly)
            #expect(throws: Problem.self) { try model.requireMigrationReady(f.library) }
            let stale = try LibraryStore.save(Document(title: Sample.note, body: Sample.text), in: f.other)
            #expect(throws: Problem.self) { try model.requireMigrationReady(stale) }
            model.editors.drafts = try f.stageDraft()
            try model.requireMigrationReady(f.other)
            model.editors.drafts = nil
            #expect(throws: Problem.self) { try model.requireMigrationReady(f.other) }
        }
    }

    @Test("后台只读标签与跨库新建标签的来源和目标均须保护")
    func tabs() async throws {
        try await isolated { f in
            let model = try await f.workspace()
            let read = Entry(library: f.library, mode: .readOnly, doc: f.note)
            let tab = try #require(EditorSession(reading: read, in: [Shelf(library: f.library, mode: .readOnly)]))
            model.tabState.open(tab, opening: .background)
            #expect(throws: Problem.self) { try model.requireMigrationReady(f.library) }
            model.tabState.remove(tab)
            let draft = EditorSession(library: f.library, document: Document(title: "", body: ""), files: [])
            draft.input.libraryID = f.other.id
            model.tabState.open(draft, opening: .background)
            #expect(throws: Problem.self) { try model.requireMigrationReady(f.library) }
            #expect(throws: Problem.self) { try model.requireMigrationReady(f.other) }
            model.tabState.remove(draft)
            model.inProgress = true
            let reserved = model.editors.draftWrites.reserve()
            try #require(reserved)
            defer { model.editors.draftWrites.release(); model.inProgress = false }
            try model.requireMigrationReady(f.library)
            model.writingClipping = true
            #expect(throws: Problem.self) { try model.requireMigrationReady(f.library) }
        }
    }

    @Test("在工作区原位切换、历史预览、授权重置和回退", arguments: [false, true])
    func workflow(personal: Bool) async throws {
        try await isolated { f in
            let model = try await f.workspace()
            let old = try #require(personal ? model.shelves.first(where: { $0.mode == .local })?.library : f.library)
            let first = try DocumentHistory.save(Document(title: Sample.note, body: Sample.text), in: old, at: f.home)
            var note = try #require(first.documents.last)
            note.body = Sample.draft
            let current = try DocumentHistory.save(note, in: first, at: f.home)
            let key = EntryKey(library: current.id, document: note.id)
            let record = try #require(try DocumentHistory.list(key, at: f.home).records.first)
            let state = try await f.workspace()
            let client = try f.registry.issue(name: Sample.first).client
            try f.registry.allow(current, for: client)
            state.panel = .migration(current)
            let preview = try LibraryMigration.inspect(current)
            try await state.applyMigration(preview) { _ in }
            let migrated = try #require(state.shelves.first { $0.id == current.id }?.library)
            #expect(migrated.markdownNative && migrated.root == current.root)
            #expect(try DocumentHistory.preview(record, for: key, at: f.home).body == Sample.text)
            #expect(try f.registry.catalog().clients.first?.grants.isEmpty == true)
            let reopened = try await f.workspace()
            let active = try #require(reopened.shelves.first { $0.id == current.id }?.library)
            #expect(active.markdownNative)
            let fresh = try #require(try f.registry.catalog().clients.first)
            try f.registry.allow(active, for: fresh)
            reopened.panel = .migration(active)
            try await reopened.applyMigration(LibraryMigration.inspect(active)) { _ in }
            #expect(try f.registry.catalog().clients.first?.grants.isEmpty == true)
            #expect(reopened.shelves.first { $0.id == current.id }?.library.revision == current.revision)
            #expect(try DocumentHistory.preview(record, for: key, at: f.home).body == Sample.text)
        }
    }

    @Test("预检后另一个进程新增草稿，交换前重读并拒绝，不提前撤权")
    func lateDraft() async throws {
        try await isolated { f in
            let model = try await f.workspace()
            let registry = f.registry
            let issued = try registry.issue(name: Sample.first)
            try registry.allow(f.library, for: issued.client)
            try model.requireMigrationReady(f.library)
            let saved = try f.stageDraft()
            #expect(throws: Problem.self) { try MigrationGate.checkDraftsAndRevoke(f.library.id, home: f.home) }
            #expect(try registry.catalog().clients.first?.grants.first?.id == f.library.id)
            #expect(try DraftStore.load(home: f.home).items == saved.items)
            model.editors.drafts = saved
            #expect(throws: Problem.self) { try model.requireMigrationReady(f.library) }
        }
    }

    @Test("仅撤销目标库的所有客户端授权，重复执行不会误撤其他库")
    func scopedRevocation() async throws {
        try await isolated { f in
            let registry = f.registry
            let first = try registry.issue(name: Sample.first).client
            let second = try registry.issue(name: Sample.second).client
            try registry.allow(f.library, for: first)
            try registry.allow(f.library, for: second)
            let refreshed = try #require(try registry.catalog().clients.first { $0.id == first.id })
            try registry.allow(f.other, for: refreshed)
            try MigrationGate.checkDraftsAndRevoke(f.library.id, home: f.home)
            try MigrationGate.checkDraftsAndRevoke(f.library.id, home: f.home)
            let clients = try registry.catalog().clients
            #expect(clients.first { $0.id == first.id }?.grants.map(\.id) == [f.other.id])
            #expect(clients.first { $0.id == second.id }?.grants.isEmpty == true)
        }
    }

    @Test("草稿损坏时停止，授权表损坏时保留原文件并阻止交换")
    func damagedState() async throws {
        try await isolated { f in
            let bytes = Data(Sample.invalid.utf8)
            let draft = f.home.appending(path: DraftPolicy.file)
            let permissions = f.home.appending(path: MCPAccess.filename)
            try bytes.write(to: draft)
            #expect(throws: Problem.self) { try MigrationGate.checkDraftsAndRevoke(f.library.id, home: f.home) }
            try FileManager.default.removeItem(at: draft)
            try bytes.write(to: permissions)
            #expect(throws: Problem.self) { try MigrationGate.checkDraftsAndRevoke(f.library.id, home: f.home) }
            #expect(try Data(contentsOf: permissions) == bytes)
        }
    }
}
