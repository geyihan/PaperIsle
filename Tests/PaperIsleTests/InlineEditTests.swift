import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct InlineEditTests {
    private let original = Document(title: "记录", body: "- [ ] 甲\r\n- [x] 乙\r\n~~~\r\n- [ ] 示例\r\n~~~",
                                    tags: ["会议"], attributes: ["作者": "王", "状态": "完成"])

    private func fixture(_ run: (URL, Entry, DraftStore) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let url = home.appending(path: "原件.txt")
        try Data("资料内容".utf8).write(to: url)
        var library = try LibraryStore.create(at: home.appending(path: "笔记"), name: "项目")
        let prior = Document(title: "之前", body: "已存在")
        library = try LibraryStore.save(prior, in: library)
        var note = original
        note.body += "\r\n[[之前]] · [[未绑定]]"
        library = try LibraryStore.save(note, in: library, importing: [url])
        library = try LibraryStore.save(Document(title: "未绑定", body: "晚于笔记创建"), in: library)
        let doc = try #require(library.documents.first(where: { $0.id == note.id }))
        #expect(doc.references == ["之前": prior.id])
        try run(home, Entry(library: library, mode: .local, doc: doc), DraftStore.load(home: home))
    }

    @Test func onlyOneApprovedDifferenceIsAccepted() throws {
        var toggle = original
        toggle.body = try #require(ChecklistParser.tasks(in: original.body).first).toggled(in: original.body)
        #expect(try InlineEdit.validated(toggle, original: original) == toggle)
        var status = try BoardStatus.updating(original, to: nil)
        #expect(try InlineEdit.validated(status, original: original) == status)
        status.body = toggle.body
        #expect(throws: Problem.self) { try InlineEdit.validated(status, original: original) }
        #expect(throws: Problem.self) { try InlineEdit.validated(original, original: original) }

        let changes: [(inout Document) -> Void] = [
            { $0.title += "变更" }, { $0.tags = [] }, { $0.attributes["作者"] = nil },
            { $0.position = 1 }, { $0.folderID = UUID() }, { $0.references["其他"] = UUID() },
            { $0.body += "文字" },
            { $0.body = $0.body.replacingOccurrences(of: "[x] 乙", with: "[ ] 乙") },
            { $0.body = $0.body.replacingOccurrences(of: "\r\n", with: "\n") }
        ]
        for change in changes {
            var other = toggle
            change(&other)
            #expect(throws: Problem.self) { try InlineEdit.validated(other, original: original) }
        }
        var code = original
        code.body = code.body.replacingOccurrences(of: "[ ] 示例", with: "[x] 示例")
        #expect(throws: Problem.self) { try InlineEdit.validated(code, original: original) }
    }

    @Test func historyStoresBothChangesAndKeepsExactBindingsAndAttachment() throws {
        try fixture { home, entry, store in
            let after = try BoardStatus.updating(entry.doc, to: "核对中")
            let shelf = Shelf(library: entry.library, mode: entry.mode)
            let updated = try InlineEdit.save(after, replacing: entry, in: shelf, drafts: store, home: home)
            let current = try #require(updated.documents.first { $0.id == after.id })
            #expect(current == after)
            #expect(current.body.utf8.elementsEqual(entry.doc.body.utf8))
            var toggle = current
            toggle.body = try #require(ChecklistParser.tasks(in: current.body).first).toggled(in: current.body)
            let replacement = Entry(library: updated, mode: .local, doc: current)
            let result = try InlineEdit.save(toggle, replacing: replacement,
                                             in: Shelf(library: updated, mode: .local), drafts: store, home: home)
            let disk = try LibraryStore.load(at: result.root)
            let live = try #require(disk.documents.first { $0.id == current.id })
            #expect(live.body.utf8.elementsEqual(toggle.body.utf8))
            #expect(live.references == entry.doc.references)
            #expect(live.sources == entry.doc.sources)
            #expect(live.attributes == after.attributes)
            let history = try DocumentHistory.list(entry.id, at: home)
            #expect(history.records.count == 2)
            let restored = try DocumentHistory.restore(try #require(history.records.first), in: disk, at: home)
            let reverted = try #require(restored.documents.first { $0.id == current.id })
            #expect(reverted.body == entry.doc.body)
            #expect(reverted.attributes == current.attributes)
            #expect(reverted.sources == entry.doc.sources)
        }
    }

    @Test func refusesBothInMemoryAndExternalDraftConflictsAndInvalidArchive() throws {
        try fixture { home, entry, store in
            let shelf = Shelf(library: entry.library, mode: entry.mode)
            let after = try BoardStatus.updating(entry.doc, to: "核对中")
            let draft = try DraftRecord(id: UUID(), library: entry.library, original: entry.doc, existing: true,
                                        folderID: nil, title: entry.doc.title, body: "草稿", tags: "",
                                        attributes: [], fileNames: [], removedNames: [], updated: Date())
            let withDraft = try store.saving(draft)
            func write(_ snapshot: DraftStore) throws {
                _ = try InlineEdit.save(after, replacing: entry, in: shelf, drafts: snapshot, home: home)
            }
            #expect(throws: Problem.self) { try write(store) }
            let cleared = try withDraft.removing(draft.id)
            #expect(throws: Problem.self) { try write(withDraft) }
            try Data("invalid".utf8).write(to: home.appending(path: DraftPolicy.file))
            #expect(throws: Problem.self) { try write(cleared) }
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
            #expect(try DocumentHistory.list(entry.id, at: home).records.isEmpty)
        }
    }

    @Test func rejectsReadOnlyAndStaleMountsAndConcurrentExternalEdit() throws {
        try fixture { home, entry, store in
            let after = try BoardStatus.updating(entry.doc, to: "新状态")
            func write(_ library: Library, mode: AccessMode) throws {
                _ = try InlineEdit.save(after, replacing: entry, in: Shelf(library: library, mode: mode),
                                        drafts: store, home: home)
            }
            for mode in [AccessMode.readOnly, .example, .editor] {
                #expect(throws: Problem.self) { try write(entry.library, mode: mode) }
            }
            let other = try LibraryStore.save(Document(title: "并发新增", body: "另一篇"), in: entry.library)
            #expect(throws: Problem.self) { try write(other, mode: .local) }
            #expect(throws: Problem.self) { try write(entry.library, mode: .local) }
            #expect(try LibraryStore.load(at: other.root).revision == other.revision)
            #expect(try DocumentHistory.list(entry.id, at: home).records.isEmpty)
        }
    }
}
