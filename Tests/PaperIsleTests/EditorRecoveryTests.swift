import Darwin
import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("整理时保护写作标签")
struct EditorRecoveryTests {
    private enum Sample {
        static let label = "核校"
        static let local = "补录"
        static let body = "新输入的 Cafe\u{301}\n"
        static let reminder = "附录.md"
        static let prior = "第一稿"
    }

    private struct Fixture {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let original = Document(title: "手记", body: Sample.prior, attributes: ["状态": Sample.prior])
        var change: LibraryChange { .addTags([original.id], [Sample.label]) }

        func create() throws -> Library {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            let empty = try LibraryStore.create(at: home.appending(path: "手记"), name: "手记")
            return try LibraryStore.save(original, in: empty)
        }

        func remove() { try? FileManager.default.removeItem(at: home) }
    }

    @Test("未改动的标签同步原文后仍为干净状态，无需关闭确认")
    func cleanTab() async throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let tab = EditorSession(library: library, document: try #require(library.documents.first), files: [])
        let rows = tab.input.attributes
        await tab.pauseOrganization()
        let snapshot = OrganizationCommit.Editor(tab)
        let result = try OrganizationCommit.apply(f.change, in: library, editors: [snapshot],
                                                  drafts: DraftStore.load(home: f.home))
        tab.adoptOrganization(try #require(result.updates[tab.id]), snapshot: snapshot, archive: result.drafts,
                              failed: result.draftFailure)
        tab.resumeOrganization()
        #expect(!tab.needsDecision && tab.input.attributes == rows && tab.input.tags == Sample.label)
        #expect(result.drafts?.items.isEmpty == true)
        #expect(tab.original == result.library.documents.first)
    }

    @Test("暂存间隔内的最新输入与标签同时落盘，原件和旧记录替换规则不变")
    func pendingEdit() async throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let doc = try #require(library.documents.first)
        var input = EditorInput(library: library, original: doc, files: [], recovered: nil, asCopy: false)
        input.body += Sample.prior
        let prior = try input.draft(id: UUID(), library: library, original: doc, existing: true)
        let store = try DraftStore.load(home: f.home).saving(prior)
        let tab = EditorSession(library: library, document: doc, files: [], recovered: prior)
        tab.input.body = Sample.body
        tab.input.tags = Sample.local
        await tab.pauseOrganization()
        let snapshot = OrganizationCommit.Editor(tab)
        let result = try OrganizationCommit.apply(f.change, in: library, editors: [snapshot], drafts: store)
        tab.adoptOrganization(try #require(result.updates[tab.id]), snapshot: snapshot, archive: result.drafts,
                              failed: result.draftFailure)
        tab.resumeOrganization()
        let record = try #require(tab.restorationDraft)
        #expect(record.id == prior.id && record.matches(result.library) && !prior.matches(result.library))
        #expect(record.body.utf8.elementsEqual(Sample.body.utf8))
        #expect(try LibraryTags.parse(tab.input.tags) == [Sample.local, Sample.label])
        #expect(try DraftStore.load(home: f.home).items == [record])
        #expect(try LibraryStore.load(at: library.root).documents.first?.body == Sample.prior)
        #expect(throws: Problem.self) { try result.drafts?.saving(prior) }
    }

    @Test("草稿锁持续占用时采用已提交的知识库，保留旧草稿及重试凭据")
    func failedPublication() async throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let doc = try #require(library.documents.first)
        var input = EditorInput(library: library, original: doc, files: [], recovered: nil, asCopy: false)
        input.body += Sample.prior
        let prior = try input.draft(id: UUID(), library: library, original: doc, existing: true)
        let store = try DraftStore.load(home: f.home).saving(prior)
        let tab = EditorSession(library: library, document: doc, files: [], recovered: prior)
        tab.input.body = Sample.body
        await tab.pauseOrganization()
        let snapshot = OrganizationCommit.Editor(tab)
        let reader = open(f.home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(reader >= .zero)
        defer { close(reader) }
        try #require(flock(reader, LOCK_SH | LOCK_NB) == .zero)
        let result = try OrganizationCommit.apply(f.change, in: library, editors: [snapshot], drafts: store)
        try #require(flock(reader, LOCK_UN) == .zero)
        #expect(result.draftFailure)
        tab.adoptOrganization(try #require(result.updates[tab.id]), snapshot: snapshot, archive: result.drafts, failed: true)
        #expect(tab.original == result.library.documents.first && tab.input.body == Sample.body)
        #expect(tab.draftStatus == WritingPolicy.notStaged && tab.restorationDraft == prior)
        #expect(try DraftStore.load(home: f.home).items == [prior])
        let next = try tab.input.draft(id: tab.id, library: result.library, original: tab.original, existing: true)
        #expect(throws: Problem.self) { try store.saving(next) }
        try #require(flock(reader, LOCK_SH | LOCK_NB) == .zero)
        #expect(throws: DraftPolicy.Contention.self) { try store.saving(next, replacingCommitted: prior) }
        try #require(flock(reader, LOCK_UN) == .zero)
        #expect(try store.saving(next, replacingCommitted: prior).items == [next])
        #expect(throws: Problem.self) { try store.saving(next, replacingCommitted: prior) }
    }

    @Test("另存使用新标识，保留当前文字和附件名称，不转移原件、移除指令和旧链接绑定")
    func independentDraft() throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        var doc = f.original
        doc.folderID = UUID()
        doc.references = [Sample.label: UUID()]
        let source = Source(name: Sample.reminder, digest: String(repeating: "a", count: 64), segments: [])
        doc.sources = [source]
        var input = EditorInput(library: library, original: doc, files: [f.home.appending(path: Sample.reminder)],
                                recovered: nil, asCopy: false)
        input.removedIDs = [source.id]
        input.pendingRemovals = [source.name]
        input.body = Sample.body
        input.tags = Sample.local
        let record = try input.independentDraft(in: library)
        let blank = try #require(record.original(in: library))
        #expect(!record.existing && record.documentID != doc.id && record.folderID == nil)
        #expect(record.body.utf8.elementsEqual(input.body.utf8) && record.attributes == input.attributes)
        #expect(record.tags == input.tags && record.title == input.title)
        #expect(blank.references.isEmpty && blank.sources.isEmpty && record.removedNames.isEmpty)
        #expect(record.fileNames == [Sample.reminder])
        #expect(try !JSONEncoder().encode(record).contains(Data(f.home.path.utf8)))
        input.title = String(repeating: Sample.label, count: Policy.maxName)
        #expect(throws: Problem.self) { try input.independentDraft(in: library) }
    }

    @Test("真正的正文冲突只允许安全另存，原文恢复后可正常保存")
    func staleSource() throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let doc = try #require(library.documents.first)
        let tab = EditorSession(library: library, document: doc, files: [])
        tab.input.body = Sample.body
        var external = doc
        external.body = Sample.local
        let revised = try LibraryStore.save(external, in: library)
        for source in [nil, revised] {
            tab.checkSource(in: source)
            #expect(!tab.ready && !tab.canKeep && tab.canSaveAsNewDraft)
            #expect(tab.original == doc && tab.input.body.utf8.elementsEqual(Sample.body.utf8))
        }
        tab.checkSource(in: library)
        #expect(tab.ready && tab.canKeep && !tab.canSaveAsNewDraft)
    }

    @Test("只替换活动位置，保留其余标签和选择，拒绝覆盖其他标签")
    func sameSlot() throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let prior = EditorSession(library: library, document: try #require(library.documents.first), files: [])
        func blank() -> EditorSession {
            EditorSession(library: library, document: Document(title: "", body: ""), files: [])
        }
        let left = blank(), right = blank(), copy = blank()
        var state = EditorTabState()
        for tab in [left, prior, right] { state.open(tab) }
        #expect(throws: Problem.self) { try state.replaceActive(prior, with: copy) }
        state.select(prior.id)
        #expect(throws: Problem.self) { try state.replaceActive(prior, with: right) }
        let version = state.orderVersion
        try state.replaceActive(prior, with: copy)
        #expect(state.tabs.map(\.id) == [left.id, copy.id, right.id])
        #expect(state.active === copy && state.orderVersion != version)
    }
}
