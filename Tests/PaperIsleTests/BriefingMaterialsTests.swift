import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct BriefingMaterialsTests {
    @Test func scopedChangesAreMergedAndNeverRevealUnavailableTitles() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let old = f.entry("旧版"), new = f.entry("换版")
        var item = ActionFixture.item("action")
        item.key = f.key
        let ids: Set<String> = [ActionFixture.facet.id]
        func page(_ shelves: [Shelf]) throws -> MaterialReviewPage {
            let index = try MaterialReviewIndex(items: [item], catalog: ActionFixture.catalog([item]),
                documents: [ActionFixture.facet.id: [f.key]], enabled: true, shelves: shelves)
            return try MaterialReviewPage(index: index, journal: MaterialReviewJournal(home: f.home))
        }
        let shelves = [Shelf(library: new.library, mode: new.mode)]
        let excluded = try MaterialReviewIndex(items: [item], catalog: ActionFixture.catalog([item]),
            documents: [ActionFixture.facet.id: [f.key]], enabled: true, shelves: shelves, excluding: [f.key])
        #expect(excluded.links.isEmpty && excluded.entries.isEmpty)
        #expect(excluded.excludedMaterials(for: item).contains(f.key))
        let original = try page(shelves)
        let link = try #require(original.index.links.last)
        try original.journal.publish(original.journal.prepare(.confirm(link, old, keepText: false)), home: f.home)
        let changed = try page(shelves)
        #expect(try BriefingMaterials(page: changed, projectIDs: ids).rows.map(\.state) == [.changed])
        #expect(try BriefingMaterials(page: changed, projectIDs: ["other"]).rows.isEmpty)
        #expect(try BriefingMaterials(page: changed, projectIDs: ids, excluding: [f.key]).rows.isEmpty)
        #expect(throws: Problem.self) { try BriefingMaterials(page: changed, projectIDs: [""]) }
        let missing = try BriefingMaterials(page: page([]), projectIDs: ids)
        #expect(missing.rows.map(\.state) == [.unavailable])
        #expect(missing.rows.first?.accessible == false)
        #expect(missing.rows.first?.title != new.doc.title)
    }
}
