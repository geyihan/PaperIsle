import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct LinkProposalTests {
    struct Fixture {
        let home: URL
        let shelf: Shelf
        let drafts: DraftStore
        let entry: Entry
        let target: Document
        let other: Document
        let alias = "交付标准"
        var binding: WikiLinks.Change { .bind(label: alias, targetID: target.id) }

        init() throws {
            let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            home = base
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let url = base.appending(path: "附件.txt")
            try Data("保留原件".utf8).write(to: url)
            var library = try LibraryStore.create(at: base.appending(path: "文库"), name: "资料")
            let primary = Document(title: alias, body: "小组甲")
            let secondary = Document(title: alias, body: "小组乙")
            let intro = Document(title: "序言", body: "开始")
            for doc in [primary, secondary, intro] { library = try LibraryStore.save(doc, in: library) }
            let body = ["## 参考 [[交付标准]]", "  ~~~~md", "[[交付标准]]", "~~~", "  ~~~~", "",
                        "𠮷 **验收** [[交付标准]]", "", "> [[序言]]", "", "\u{60}[[交付标准]]\u{60}"].joined(separator: "\r\n")
            let note = Document(title: "发布", body: body, tags: ["项目"], attributes: ["状态": "进行中"])
            library = try LibraryStore.save(note, in: library, importing: [url])
            target = try #require(library.documents.first { $0.id == primary.id })
            other = try #require(library.documents.first { $0.id == secondary.id })
            let current = try #require(library.documents.first { $0.id == note.id })
            entry = Entry(library: library, mode: .local, doc: current)
            shelf = Shelf(library: library, mode: entry.mode)
            drafts = try DraftStore.load(home: base)
        }

        func cleanup() { try? FileManager.default.removeItem(at: home) }
    }

    @Test func bindingResolvesExactlyTheVisibleLabelsAndPreservesHistory() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let proposal = try LinkProposal.make(change: f.binding, source: f.entry)
        #expect(proposal.preview.occurrences == 2)
        #expect(proposal.preview.priorID == nil)
        #expect(!proposal.preview.appended)
        #expect(try LibraryStore.load(at: f.shelf.library.root).revision == f.shelf.library.revision)
        let updated = try proposal.save(in: f.shelf, drafts: f.drafts, home: f.home)
        let doc = try #require(updated.documents.first { $0.id == f.entry.doc.id })
        var expected = f.entry.doc
        expected.references[f.alias] = f.target.id
        #expect(doc == expected)
        #expect(doc.body.utf8.elementsEqual(f.entry.doc.body.utf8))
        let live = Entry(library: updated, mode: .local, doc: doc)
        let page = ReadingPage(entry: live, sourceID: nil)
        #expect(page.referenceCounts[f.alias] == 2)
        #expect(page.documentLinks.filter { $0.key.document == f.target.id }.count == 2)
        let graph = LibraryGraphData(updated.documents.map { Entry(library: updated, mode: .local, doc: $0) })
        #expect(graph.edges.filter { $0.target.document == f.target.id && $0.source == f.entry.id }.count == 1)
        let reroute = try LinkProposal.make(change: .bind(label: f.alias, targetID: f.other.id), source: live)
        #expect(reroute.preview.priorID == f.target.id)
        let switched = try reroute.save(in: Shelf(library: updated, mode: .local), drafts: f.drafts, home: f.home)
        let selected = try #require(switched.documents.first { $0.id == doc.id })
        #expect(selected.references[f.alias] == f.other.id)
        let comparison = HistoryComparison(previous: doc, current: selected)
        #expect(comparison.fields.map(\.label) == ["链接绑定"])
        #expect(comparison.lines.isEmpty)
        let history = try DocumentHistory.list(f.entry.id, at: f.home)
        #expect(history.records.count == 2)
        let checkpoint = try #require(history.records.first)
        let restored = try DocumentHistory.restore(checkpoint, in: switched, at: f.home)
        let original = try #require(restored.documents.first { $0.id == doc.id })
        #expect(original.references == doc.references)
        #expect(original.sources == doc.sources)
        #expect(original.body.utf8.elementsEqual(doc.body.utf8))
    }

    @Test func newIncomingReferenceChangesOnlyTheSource() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let request = WikiLinks.Change.add(label: "复核范围", targetID: f.other.id)
        let proposal = try LinkProposal.make(change: request, source: f.entry)
        #expect(proposal.preview.appended)
        #expect(proposal.preview.document.body == f.entry.doc.body + "\r\n\r\n[[复核范围]]")
        let changed = try proposal.save(in: f.shelf, drafts: f.drafts, home: f.home)
        let reopened = try LibraryStore.load(at: changed.root)
        let focus = try #require(reopened.documents.first { $0.id == f.other.id })
        #expect(focus == f.other)
        let target = Entry(library: reopened, mode: .local, doc: focus)
        #expect(DocumentRelationIndex(target).incoming.map(\.key) == [f.entry.id])
        #expect(try DocumentHistory.list(target.id, at: f.home).records.isEmpty)
        #expect(try DocumentHistory.list(f.entry.id, at: f.home).records.count == 1)
        let source = try #require(reopened.documents.first { $0.id == f.entry.doc.id })
        #expect(source.references[f.alias] == nil)
        #expect(source.references["复核范围"] == focus.id)
        #expect(source.sources == f.entry.doc.sources)
        #expect(throws: Problem.self) {
            try LinkProposal.make(change: .add(label: "返向", targetID: f.entry.doc.id), source: target)
        }
    }

    @Test func refusesDraftsInAnotherProcessAndOldVersions() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let p = try LinkProposal.make(change: f.binding, source: f.entry)
        let draft = try DraftRecord(id: UUID(), library: f.entry.library, original: f.entry.doc, existing: true,
                                    folderID: nil, title: f.entry.doc.title, body: "未完成", tags: "",
                                    attributes: [], fileNames: [], removedNames: [], updated: Date())
        let pending = try f.drafts.saving(draft)
        #expect(throws: Problem.self) { try p.save(in: f.shelf, drafts: f.drafts, home: f.home) }
        let cleared = try pending.removing(draft.id)
        #expect(throws: Problem.self) { try p.save(in: f.shelf, drafts: pending, home: f.home) }
        let newer = try LibraryStore.save(Document(title: "后来", body: "外部修改"), in: f.entry.library)
        #expect(throws: Problem.self) { try p.save(in: Shelf(library: newer, mode: .local), drafts: cleared, home: f.home) }
        #expect(throws: Problem.self) { try p.save(in: f.shelf, drafts: cleared, home: f.home) }
        #expect(try LibraryStore.load(at: newer.root).revision == newer.revision)
        #expect(try DocumentHistory.list(f.entry.id, at: f.home).records.isEmpty)
    }

    @Test func staleTargetOrPermissionsRejectBeforeChangingDisk() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let p = try LinkProposal.make(change: f.binding, source: f.entry)
        let library = f.shelf.library
        for mode in [AccessMode.readOnly, .example] {
            let source = Entry(library: library, mode: mode, doc: f.entry.doc)
            #expect(throws: Problem.self) { try LinkProposal.make(change: f.binding, source: source) }
            #expect(throws: Problem.self) { try p.save(in: Shelf(library: library, mode: mode), drafts: f.drafts, home: f.home) }
        }
        let gone = library.documents.filter { $0.id != f.target.id }
        var renamed = f.target
        renamed.title = "已重命名"
        for docs in [gone, gone + [renamed]] {
            let fake = Library(id: library.id, name: library.name, revision: library.revision, root: library.root, documents: docs)
            #expect(throws: Problem.self) { try p.save(in: Shelf(library: fake, mode: .local), drafts: f.drafts, home: f.home) }
        }
        #expect(try DocumentHistory.list(f.entry.id, at: f.home).records.isEmpty)
        #expect(try LibraryStore.load(at: library.root).revision == library.revision)
    }
}
