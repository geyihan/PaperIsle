import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@Suite("知识库整理与已关闭的草稿")
struct OrganizationCommitTests {
    private enum Sample {
        static let tag = "待校对", renamed = "已校对", local = "待补充"
        static let pending = ["排版.md", "排版.md"], attachment = "校样.txt"
        static let body = "未完成的正文\n\tCafe\u{301}\n"
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let target = LibraryFolder(name: "校对"), other = LibraryFolder(name: "排版")
        let first = Document(title: "上篇", body: "上篇原文", tags: [Sample.tag])
        let second = Document(title: "下篇", body: "下篇原文", tags: [Sample.tag])
        let unrelated = Document(title: "索引", body: "索引原文")
        var home: URL { root.appending(path: "草稿箱", directoryHint: .isDirectory) }
        var selection: Set<UUID> { [first.id, second.id] }
        func remove() { try? FileManager.default.removeItem(at: root) }

        func create() throws -> Library {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let file = root.appending(path: Sample.attachment)
            try Data("原始校样".utf8).write(to: file)
            var library = try LibraryStore.create(at: root.appending(path: "书稿"), name: "书稿")
            for folder in [target, other] {
                library = try LibraryStore.organize(.create(folder), in: library)
            }
            library = try LibraryStore.save(first, in: library, importing: [file])
            library = try LibraryStore.save(second, in: library)
            return try LibraryStore.save(unrelated, in: library)
        }

        func draft(_ document: Document, in library: Library, folder: UUID? = nil,
                   tags: String? = nil, existing: Bool = true) throws -> DraftRecord {
            let original = library.documents.first { $0.id == document.id } ?? document
            return try DraftRecord(id: UUID(), library: library, original: original, existing: existing,
                                   folderID: folder, title: "", body: Sample.body,
                                   tags: tags ?? original.tags.joined(separator: LibraryTags.separator),
                                   attributes: [.init(name: "", value: "尚未命名")],
                                   fileNames: Sample.pending, removedNames: original.sources.map(\.name))
        }

        func expectRejected(_ change: LibraryChange, in library: Library, drafts: DraftStore) throws {
            let manifest = library.root.appending(path: Policy.manifest)
            let archive = home.appending(path: DraftPolicy.file)
            let before = try Data(contentsOf: manifest), records = try Data(contentsOf: archive)
            #expect(throws: Problem.self) {
                try OrganizationCommit.apply(change, in: library, editors: [], drafts: drafts)
            }
            #expect(try Data(contentsOf: manifest) == before)
            #expect(try Data(contentsOf: archive) == records)
        }
    }

    @Test("批量改标签、移动和重排后仍按原标识恢复，保留正文原始字节、属性和附件提醒")
    func recoverClosedDrafts() throws {
        let f = Fixture()
        defer { f.remove() }
        var library = try f.create()
        let stale = try f.draft(f.first, in: library)
        var revised = try #require(library.documents.first { $0.id == f.first.id })
        revised.body += "，已修订"
        library = try LibraryStore.save(revised, in: library)
        #expect(!stale.matches(library))
        let a = try f.draft(f.first, in: library), b = try f.draft(f.second, in: library)
        let other = try f.draft(f.unrelated, in: library, tags: "#索引，")
        var store = try DraftStore.load(home: f.home).saving(a).saving(stale).saving(other).saving(b)
        let recordIDs = store.items.map(\.id)
        let order = [f.second.id, f.first.id]
        let changes: [LibraryChange] = [.renameTag(Sample.tag, Sample.renamed),
                                        .moveDocuments(f.selection, f.target.id), .orderDocuments(f.target.id, order)]
        for change in changes {
            let result = try OrganizationCommit.apply(change, in: library, editors: [], drafts: store)
            #expect(!result.draftFailure)
            library = try LibraryStore.load(at: library.root)
            #expect(result.library.revision == library.revision)
            store = try #require(result.drafts)
            let records = try DraftStore.load(home: f.home).items
            #expect(store.items == records)
            #expect(records.map(\.id) == recordIDs)
            #expect(records.contains(other) && records.contains(stale))
            #expect(!stale.matches(library))
            for prior in [a, b] {
                let record = try #require(records.first { $0.id == prior.id })
                let original = try #require(record.original(in: library))
                #expect(original.id == prior.documentID && record.folderID == original.folderID)
                #expect(record.tags == Sample.renamed && original.tags == [Sample.renamed])
                #expect(record.title == prior.title && record.body.utf8.elementsEqual(prior.body.utf8))
                #expect(record.updated == prior.updated)
                #expect(record.attributes == prior.attributes && record.fileNames == Sample.pending)
                #expect(record.removedNames == prior.removedNames)
            }
        }
        #expect(a.removedNames == [Sample.attachment])
        for (rank, id) in order.enumerated() {
            let document = try #require(library.documents.first { $0.id == id })
            #expect(document.folderID == f.target.id && document.position == rank)
        }
        #expect(library.documents.first { $0.id == revised.id }?.body == revised.body)
    }

    @Test("一篇草稿选择了不同目录或对同一标签另有改名时，整批拒绝")
    func rejectConflictingFields() throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let a = try f.draft(f.first, in: library)
        let b = try f.draft(f.second, in: library, folder: f.other.id, tags: Sample.local)
        let store = try DraftStore.load(home: f.home).saving(b).saving(a)
        try f.expectRejected(.moveDocuments(f.selection, f.target.id), in: library, drafts: store)
        try f.expectRejected(.renameTag(Sample.tag, Sample.renamed), in: library, drafts: store)
    }

    @Test("草稿指定的空目录不可删除，包括尚未首次保存的笔记", arguments: [true, false])
    func rejectRemovingTarget(existing: Bool) throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let note = existing ? f.first : Document(title: "", body: "")
        let record = try f.draft(note, in: library, folder: f.target.id, existing: existing)
        let store = try DraftStore.load(home: f.home).saving(record)
        try f.expectRejected(.removeEmpty(f.target.id), in: library, drafts: store)
    }

    @Test("不可读取的草稿箱不能当作空箱，仍可做不影响草稿的目录整理")
    func unavailableDrafts() throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let draft = try f.draft(f.first, in: library, folder: f.target.id)
        _ = try DraftStore.load(home: f.home).saving(draft)
        let changes: [LibraryChange] = [.removeEmpty(f.target.id), .addTags(f.selection, [Sample.local])]
        for change in changes {
            #expect(throws: Problem.self) {
                try OrganizationCommit.apply(change, in: library, editors: [], drafts: nil)
            }
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
        }
        let rename = LibraryChange.rename(f.target.id, Sample.renamed)
        let safe = try OrganizationCommit.apply(rename, in: library, editors: [], drafts: nil)
        #expect(safe.library.folders.first { $0.id == f.target.id }?.name == Sample.renamed)
        #expect(draft.matches(safe.library) && safe.drafts == nil)
        #expect(try DraftStore.load(home: f.home).items == [draft])
    }

    @Test("另一进程追加草稿后，即使本机快照中没有待更新的草稿也应拒绝", arguments: [true, false])
    func rejectChangedArchive(localAffected: Bool) throws {
        let f = Fixture()
        defer { f.remove() }
        let library = try f.create()
        let a = try f.draft(localAffected ? f.first : f.unrelated, in: library)
        let b = try f.draft(f.second, in: library)
        let store = try DraftStore.load(home: f.home).saving(a)
        let concurrent = try DraftStore.load(home: f.home).saving(b)
        try f.expectRejected(.moveDocuments(f.selection, f.target.id), in: library, drafts: store)
        #expect(try DraftStore.load(home: f.home).items == concurrent.items)
    }
}
