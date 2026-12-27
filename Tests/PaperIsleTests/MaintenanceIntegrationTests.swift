import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@Suite(.serialized)
struct MaintenanceIntegrationTests {
    @Test func legacyContextIsRecoveredFromPrivateHistoryWithoutRestoringDocument() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let library = try LibraryStore.create(at: f.home.appending(path: "demo"), name: "资料")
        let first = try LibraryStore.save(Document(title: "发布", body: "服务监听 8080 端口"), in: library)
        let original = try #require(first.documents.first)
        let entry = Entry(library: first, mode: .local, doc: original)
        let page = ReadingPage(entry: entry, sourceID: nil)
        let clip = try ClippingAnchor.capture(entry: entry, page: page,
                                              selection: (page.text as NSString).range(of: "8080"))
        var next = original
        next.body = "服务监听 9080 端口"
        let current = try DocumentHistory.save(next, in: first, at: f.home)
        let latest = try #require(current.documents.first)
        let found = try LocationReview.inspect(clip, entry: Entry(library: current, mode: .local, doc: latest), home: f.home)
        #expect(found.history?.contains("8080") == true)
        #expect(found.candidates.first?.quote == "9080")
        #expect(try LibraryStore.load(at: current.root).revision == current.revision)
    }

    @MainActor @Test func ordinaryUpdateFromReviewThroughEditorIsNotSaved() async throws {
        try await CitationFixture.run { model, note, source in
            var doc = note.doc
            doc.body = "\(source.libraryName) · [在纸屿中打开](\(source.id.link))\n\n> 旧内容\n\n**批注**　保持不变"
            let library = try LibraryStore.save(doc, in: note.library)
            model.refresh()
            let session = CitationPanelSession()
            let limit = ContinuousClock.now.advanced(by: .seconds(10))
            while !model.canReviewCitations || model.indexStatus == .working || model.recognition.busy {
                try #require(ContinuousClock.now < limit)
                try await Task.sleep(for: .milliseconds(10))
            }
            model.checked = [note.id]
            model.showCitationReview()
            session.start(model)
            try await CitationFixture.settle(session, model)
            let old = try #require(session.report?.findings.first)
            #expect(old.canSelectPassage)
            session.propose(old.id, text: "当前文字", in: model)
            try await CitationFixture.settle(session, model)
            let verified = try #require(session.report?.findings.first)
            try #require(verified.canPropose)
            session.mark(old.id, included: true, in: model)
            session.prepare(model)
            try await CitationFixture.settle(session, model)
            let preview = try #require(session.preview)
            #expect(preview.body == doc.body.replacingOccurrences(of: "旧内容", with: "当前文字"))
            session.confirm(model)
            try await CitationFixture.settle(session, model)
            let tab = try #require(model.activeEditor)
            #expect(tab.hasEdits && tab.input.body == preview.body)
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
            model.releaseEditor(tab)
        }
    }

    @Test func capacityColdWarmAndOneChange() throws {
        let id = UUID()
        let article = Document(title: "来源", body: "独一原文")
        let key = EntryKey(library: id, document: article.id)
        let citation = "资料 · [在纸屿中打开](\(key.link))\n\n> 独一原文"
        var docs = [article]
        for number in 1..<CitationPolicy.maxDocuments {
            docs.append(Document(title: "资料\(number)", body: number <= CitationPolicy.maxCitations ? citation : "独立笔记"))
        }
        func select() -> SemanticSelection {
            let shelf = Library(id: id, name: "资料", revision: UUID(),
                                root: FileManager.default.temporaryDirectory, documents: docs)
            return SemanticSelection(shelves: [.init(library: shelf, mode: .local)], state: .init(), scope: .all)
        }
        let clock = ContinuousClock()
        let start = clock.now
        let first = try CitationAnalysis(selection: select(), prior: CitationCache())
        let warmStart = clock.now
        let next = try CitationAnalysis(selection: select(), prior: first.cache)
        let changeStart = clock.now
        docs[0].body = "替换文字"
        let changed = try CitationAnalysis(selection: select(), prior: next.cache)
        let finished = clock.now
        print("Maintenance synthetic cold \(start.duration(to: warmStart)), warm \(warmStart.duration(to: changeStart)), change \(changeStart.duration(to: finished))")
        #expect(first.scanned == CitationPolicy.maxDocuments)
        #expect(next.scanned == 0 && next.cache.reused == 1)
        #expect(changed.scanned == 1 && changed.changedSources == [key])
        #expect(changed.findings.count == CitationPolicy.maxCitations)
        #expect(changed.findings.allSatisfy { $0.state == .missing })
        docs[docs.count - 1].body = citation
        #expect(throws: Problem.self) { try CitationAnalysis(selection: select(), prior: changed.cache) }
    }

    @Test func batchByteBudgetIsUnchangedWhenWarm() throws {
        let page = String(repeating: "x", count: Policy.maxNote)
        let full = CitationPolicy.maxBytes / page.utf8.count
        var docs = (0..<full).map { Document(title: "文档\($0)", body: page) }
        docs.append(Document(title: "边界", body: String(page.prefix(CitationPolicy.maxBytes % page.utf8.count))))
        let id = UUID()
        func selection() -> SemanticSelection {
            let library = Library(id: id, name: "资料", revision: UUID(),
                                  root: FileManager.default.temporaryDirectory, documents: docs)
            return SemanticSelection(shelves: [.init(library: library, mode: .local)], state: .init(), scope: .all)
        }
        let cache = try CitationAnalysis(selection: selection(), prior: CitationCache()).cache
        #expect(cache.notes.count == docs.count)
        docs[docs.count - 1].body += "y"
        #expect(throws: Problem.self) { try CitationAnalysis(selection: selection(), prior: cache) }
    }
}

extension MaintenanceIntegrationTests {
    @MainActor @Test func fullLegacyNotebookReopensWithoutGeneratingALocationArchive() throws {
        struct Legacy: Encodable {
            let schema = 1
            let items: [Clipping]
        }
        let fixture = try LocationFixture()
        defer { fixture.clean() }
        let text = String(repeating: "a", count: ClippingPolicy.maxItems)
        let source = fixture.entry(text)
        let page = ReadingPage(entry: source, sourceID: nil)
        let start = (page.text as NSString).range(of: text).location
        let rows = try (0..<ClippingPolicy.maxItems).map {
            try ClippingAnchor.capture(entry: source, page: page, selection: NSRange(location: start + $0, length: 1))
        }
        let file = fixture.home.appending(path: ClippingPolicy.fileName)
        let data = try JSONEncoder().encode(Legacy(items: rows))
        try data.write(to: file)
        let store = ClippingStore(file: file)
        #expect(store.items.count == rows.count)
        #expect(ClippingAnchor.locateAll(store.items, entry: source, page: page).count == rows.count)
        #expect(try Data(contentsOf: file) == data)
        #expect(!FileManager.default.fileExists(atPath: fixture.home.appending(path: LocationPolicy.file).path))
    }

    @Test func oldLocationCannotBeCommittedAgainstAReplacedPDF() throws {
        let fixture = try LocationFixture()
        defer { fixture.clean() }
        let sample = try PDFOriginalFixture.request(at: fixture.home)
        let item = sample.item
        let output = LocationRequest(original: item, prior: nil, entry: sample.entry,
                                     source: item.sourceID, home: fixture.home)
        let candidate = try #require(try output.inspect(search: "").candidates.first)
        let attachment = try #require(sample.entry.doc.sources.first)
        let url = try LibraryStore.sourceURL(attachment, in: sample.entry.library)
        try Data("changed".utf8).write(to: url, options: .atomic)
        #expect(throws: Problem.self) { try output.prepare(candidate) }
    }
}
