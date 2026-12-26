import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct OCRCatalogueTests {
    private struct Fixture {
        let shelf: Shelf
        let index: OCRIndex
        let first: Source
        let second: Source
        let entry: Entry
        let outer = LibraryFolder(name: "交接")
        let nested: LibraryFolder

        init() throws {
            let digest = String(repeating: "a", count: OCRCachePolicy.digestLength)
            first = Source(name: "原稿.pdf", digest: digest, segments: [.init(locator: "第 1 页", text: "原生可检索")])
            second = Source(name: "副本.pdf", digest: digest, segments: first.segments)
            nested = LibraryFolder(name: "归档", parentID: outer.id)
            let one = Document(title: "签收单", body: "正文词语", sources: [first], folderID: nested.id, tags: ["产品"])
            let two = Document(title: "报告", body: "", sources: [second])
            let other = Document(title: "普通笔记", body: "正文词语")
            let lib = Library(id: UUID(), name: "市场", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: [one, two, other], folders: [outer, nested])
            entry = Entry(library: lib, mode: .readOnly, doc: one)
            shelf = Shelf(library: lib, mode: entry.mode)
            let pages = [OCRPage(number: 3, text: "东区交付计划\nOrbit 2026"), OCRPage(number: 8, text: "请复核 Orbit")]
            index = OCRIndex(records: [digest: try OCRRecord(digest: digest, kind: .pdf, pageCount: 9, pages: pages)])
        }

        func results(_ text: String, candidates: Set<EntryKey>? = nil, scope: Scope = .all,
                     state: LocalState = LocalState()) throws -> CatalogueResult {
            try Catalogue.evaluate(shelves: [shelf], state: state, scope: scope, query: AdvancedQuery(text),
                                   candidates: candidates, recognized: index)
        }
    }

    @Test("客户目录展开去重，单项目和失效目录不借同名路径扩大搜索，OCR 定位到原页")
    func customerFolderContents() throws {
        let f = try Fixture()
        let customer = OmniCatalog.Folder(id: "customer", name: "读书会", parentID: nil)
        let project = OmniCatalog.Project(id: "project", name: "资料复核", folderID: customer.id)
        let catalog = OmniCatalog(folders: [customer], projects: [project], taskIDs: [], parents: [:])
        let keys = [f.outer, f.nested].map { CustomerDirectory(library: f.shelf.id, folder: $0.id) }
        func page(_ term: String, links: [CustomerDirectory], scope: PlanWorkScope = .init()) throws -> OmniProjectDocumentPage {
            try .init(projectIDs: [project.id], editable: nil, catalog: catalog, documents: [:], items: [],
                      shelves: [f.shelf], indexes: [:], query: term, customer: customer.id, directories: links,
                      workScope: scope, ocr: f.index, allowUnlinked: false)
        }
        let all = try page("", links: keys)
        #expect(all.rows.map(\.id) == [f.entry.id])
        #expect(all.rows.first?.source.shared == true)
        let ocr = try page("Orbit", links: [keys[0]])
        #expect(ocr.rows.map(\.id) == [f.entry.id])
        #expect(ocr.rows.first?.hit?.recognizedPage == 3)
        #expect(ocr.rows.first?.hit?.sourceID == f.first.id)
        #expect(try page("原生可检索", links: keys).rows.first?.hit?.segmentIndex == 0)
        for term in ["产品", "原稿.pdf", "签收单", "正文词语"] {
            #expect(try page(term, links: keys).rows.map(\.id) == [f.entry.id])
        }
        let stale = CustomerDirectory(library: f.shelf.id, folder: UUID())
        let other = CustomerDirectory(library: UUID(), folder: f.outer.id)
        #expect(try page("Orbit", links: [stale, other]).rows.isEmpty)
        #expect(throws: Problem.self) { try page("Orbit", links: keys, scope: .init(excludedProjects: [project.id])) }
        let single = try OmniProjectDocumentPage(projectIDs: [project.id], editable: project.id, catalog: catalog,
            documents: [:], items: [], shelves: [f.shelf], indexes: [:], query: "签收单", projectFolderID: customer.id,
            ocr: f.index, allowUnlinked: false)
        #expect(single.rows.isEmpty)
    }

    @Test func addsMatchesMissedBySQLiteWithPerDocumentIdentityAndPhysicalPage() throws {
        let f = try Fixture()
        let hits = try f.results("ORBIT", candidates: [])
        #expect(hits.entries.count == 2)
        #expect(hits.matches == (try f.results("ORBIT")).matches)
        let first = try #require(hits.matches[f.entry.id])
        #expect(first.sourceID == f.first.id)
        #expect(first.recognizedPage == 3)
        #expect(first.location.contains("第 3 页"))
        #expect(first.snippet.contains("Orbit 2026"))
        #expect(first.segmentIndex == nil)
        #expect(ReadingSearchTarget(first, in: f.entry) == nil)
        #expect(OCRFocus(first, entry: f.entry, index: f.index)?.page == 3)
        #expect(OCRFocus(first, entry: f.entry, index: OCRIndex()) == nil)
        let other = try #require(hits.entries.first { $0.id != f.entry.id })
        #expect(hits.matches[other.id]?.sourceID == f.second.id)
        #expect(OCRFocus(first, entry: other, index: f.index) == nil)
        #expect(f.entry.doc.sources.first?.segments.count == 1)
        #expect(!f.entry.doc.matches("ORBIT"))
    }

    @Test func mixedQueryAndExclusionsRespectNativeTermsScopeMetadataAndFavorites() throws {
        let f = try Fixture()
        let q = try f.results("type:pdf tag:产品 复核 folder:交接", candidates: [])
        #expect(q.entries.map(\.id) == [f.entry.id])
        #expect(q.matches[f.entry.id]?.recognizedPage == 8)
        #expect(try f.results("原生可检索 复核").entries.count == 2)
        #expect(try f.results("复核 正文词语").matches[f.entry.id]?.sourceID == nil)
        #expect(try f.results("原生可检索").matches[f.entry.id]?.segmentIndex == 0)
        #expect(try f.results("原生可检索").matches[f.entry.id]?.recognizedPage == nil)
        #expect(try f.results("正文词语 -ORBIT").entries.map(\.doc.title) == ["普通笔记"])
        #expect(try f.results("type:image ORBIT").entries.isEmpty)
        #expect(try f.results("ORBIT", scope: .folder(f.shelf.id, f.outer.id)).entries.count == 1)
        var state = LocalState()
        state.favorites.insert(f.entry.id)
        #expect(try f.results("复核", scope: .saved, state: state).entries.map(\.id) == [f.entry.id])
    }

    @Test func smartRuleOnlyMatchStillNavigatesToItsOriginal() throws {
        let f = try Fixture()
        var state = LocalState()
        var rule = SmartRule()
        rule.name = "交付检索"
        rule.query = "复核"
        rule.tag = "产品"
        state.rules = [rule]
        let result = try f.results("", scope: .smart(rule.id), state: state)
        #expect(result.entries.map(\.id) == [f.entry.id])
        #expect(result.matches[f.entry.id]?.recognizedPage == 8)
        #expect(try f.results("-复核", scope: .smart(rule.id), state: state).entries.isEmpty)
        #expect(try f.results("原生可检索", scope: .smart(rule.id), state: state).matches[f.entry.id]?.segmentIndex == 0)
    }

    @Test func rejectsOutdatedPageBadTermWrongFormatAndSimultaneousTargets() throws {
        let f = try Fixture()
        func focus(_ number: Int, term: String, segment: Int? = nil) -> OCRFocus? {
            let hit = SearchHit(score: 1, term: term, sourceID: f.first.id, snippet: term, location: "",
                                segmentIndex: segment, recognizedPage: number)
            return OCRFocus(hit, entry: f.entry, index: f.index)
        }
        #expect(focus(0, term: "Orbit") == nil)
        #expect(focus(3, term: "复核") == nil)
        #expect(focus(8, term: "复核", segment: 0) == nil)
        #expect(focus(8, term: "\n") == nil)
        #expect(focus(8, term: String(repeating: "a", count: Policy.maxQuery + 1)) == nil)
        let other = Source(name: "错配.png", digest: f.first.digest, segments: [])
        #expect(f.index[other] == nil)
    }

    @Test func inventoryScopesFilterAndDeduplicateWithoutCollapsingDocumentReferences() throws {
        let f = try Fixture()
        let inventory = try OCRInventory([f.shelf])
        #expect(inventory.counts[f.first.digest] == 2)
        #expect(inventory.contents(.folder(f.shelf.id, f.outer.id)).count == 1)
        #expect(inventory.contents(.folder(f.shelf.id, UUID())).isEmpty)
        #expect(inventory.contents(.document(f.entry.id)).first?.source == f.first)
        #expect(inventory.contents(.original(f.entry.id, f.second.id)).isEmpty)
        let ids = inventory.items.map(\.id)
        #expect(try inventory.batch(ids, version: inventory.id).count == 1)
        #expect(throws: Error.self) { try inventory.batch(ids, version: UUID()) }
        #expect(throws: Error.self) { try inventory.batch([], version: inventory.id) }
        #expect(throws: Error.self) { try OCRInventory([f.shelf, f.shelf]) }
        func rows(_ category: OCRStatus, _ query: String, failures: Set<String> = []) throws -> OCRRows {
            let filter = OCRFilter(inventory: inventory.id, generation: UUID(), scope: .all, category: category, query: query)
            return try OCRRows(filter, inventory: inventory, index: f.index, failures: failures)
        }
        #expect(try rows(.ready, "").unique.count == 1)
        #expect(try rows(.all, "").ids.count == 2)
        #expect(try rows(.all, "副本").ids.first?.source == f.second.id)
        #expect(try rows(.pending, "").ids.isEmpty)
        #expect(try rows(.failed, "", failures: [f.first.digest]).pending.count == 1)
        #expect(throws: Error.self) { try rows(.all, "\n") }
        #expect(throws: Error.self) { try rows(.all, String(repeating: "a", count: Policy.maxQuery + 1)) }
    }

    @Test func textSearchNavigatesMultipleHitsAndMatchesUTF16Offsets() throws {
        let f = try Fixture()
        let record = try #require(f.index[f.first])
        let matches = OCRPageMatches("orbit", pages: record.pages)
        #expect(matches.hits.map(\.page) == [3, 8])
        #expect(matches.position(8) == 1)
        #expect(matches.step(from: 0, backwards: true) == 1)
        #expect(matches.step(from: 1, backwards: false) == 0)
        let first = try #require(matches.hits.first)
        #expect((record.pages[0].text as NSString).substring(with: first.range) == "Orbit")
        let large = OCRPageMatches("词", pages: [.init(number: 1, text: String(repeating: "词", count: ReadingPolicy.matchLimit + 1))])
        #expect(large.truncated)
        #expect(large.hits.count == ReadingPolicy.matchLimit)
        #expect(OCRPageMatches("", pages: record.pages).hits.isEmpty)
    }
}
