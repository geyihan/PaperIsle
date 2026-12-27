import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct MaterialReviewSuggestionsTests {
    @Test func offlineRankingExcludesRelatedAndUnavailableDocumentsBeforeCutoff() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let docs = ["direct", "supplement", "project", "pending", "missing", "match", "related"].map {
            Document(title: $0, body: $0 == "related" ? "release guide" : "release checklist")
        }
        let lib = Library(id: f.key.library, name: "素材", revision: UUID(), root: f.home, documents: docs,
                          pendingIdentities: [docs[3].id: "pending"], missingReferences: [docs[4].id])
        let shelf = Shelf(library: lib, mode: .readOnly)
        func key(_ i: Int) -> EntryKey { EntryKey(library: lib.id, document: docs[i].id) }
        var item = ActionFixture.item("review")
        item.title = "release checklist"
        item.key = key(0)
        try item.appendMaterials([.init(key: key(1), anchor: nil)])
        let index = try MaterialReviewIndex(items: [item], catalog: ActionFixture.catalog([item]),
            documents: [ActionFixture.facet.id: [key(2)]], enabled: true, shelves: [shelf])
        func recommend(_ blocked: Set<UUID>) throws -> MaterialReviewSuggestions {
            try MaterialReviewSuggestions(index: index, owner: MaterialReviewIndex.owner(item), shelf: shelf,
                state: .init(), blocked: blocked, encoder: .init(detect: { _ in .english }, load: { _ in nil }),
                sessionID: UUID())
        }
        let results = try recommend([]).results
        #expect(results.usedFallback)
        #expect(results.hits.map(\.id) == [key(5), key(6)])
        #expect(results.hits.last?.method == .overlap)
        #expect(throws: Problem.self) { try recommend([lib.id]) }
    }
}

extension MaterialReviewSuggestionsTests {
    @Test func customerTagHidesProjectRowsWithoutPromotingTheirDocuments() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let folder = OmniCatalog.Folder(id: "branch", name: "工作", parentID: nil)
        let project = OmniCatalog.Project(id: "project", name: "交付", folderID: folder.id)
        let tag = ActionFixture.wait
        let directory = OmniCatalog(folders: [folder], projects: [project], taskIDs: [], parents: [:], tags: [tag],
                                    plannedDates: [:], displayOnly: [], completionStates: [:])
        let scope = OmniCustomerScope(folderID: folder.id, tagID: tag.id, sources: .all)
        let facet = try #require(try directory.projectFacets().first)
        let item = PlanItem(title: "release checklist", project: facet, tags: [tag])
        let shelf = Shelf(library: f.entry(item.title).library, mode: .readOnly)
        let index = try MaterialReviewIndex(items: [item], catalog: directory, documents: [facet.id: [f.key]],
                                            customer: scope, enabled: true, shelves: [shelf])
        #expect(index.links.isEmpty && index.entries.isEmpty)
        #expect(index.tasks == [item])
        let result = try MaterialReviewSuggestions(index: index, owner: MaterialReviewIndex.owner(item), shelf: shelf,
            state: .init(), blocked: [], encoder: .init(detect: { _ in .english }, load: { _ in nil }), sessionID: UUID())
        #expect(result.results.inspected == 0)
    }
}
