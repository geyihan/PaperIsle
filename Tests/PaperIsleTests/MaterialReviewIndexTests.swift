import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct MaterialReviewIndexTests {
    typealias Index = MaterialReviewIndex
    @Test func distinctLibrariesAndUnavailableSources() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let e = f.entry("原文")
        let other = EntryKey(library: UUID(), document: e.id.document)
        var item = PlanItem(title: "任务", key: e.id)
        try item.appendMaterials([.init(key: other, anchor: nil)])
        let shelf = Shelf(library: e.library, mode: .readOnly)
        let index = try Index(items: [item], shelves: [shelf])
        #expect(index.links.map(\.role) == [.primary, .supplement])
        #expect(index.entries[e.id]?.doc.body == "原文")
        #expect(index.entries[other] == nil)
        #expect(try Index(items: [item], shelves: [shelf], blocked: [shelf.id]).entries.isEmpty)
        #expect(throws: Problem.self) { try Index(items: [item], shelves: [shelf, shelf]) }
        #expect(throws: Problem.self) { try Index(items: [item, item], shelves: []) }
        item.status = .cancelled
        #expect(try Index(items: [item], shelves: []).tasks.isEmpty)
    }

    @Test func noBranchFallbackOrHistoricalDescendants() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var items = ["parent", "child", "older"].map(ActionFixture.item)
        items[1].key = f.key
        items[2].key = f.key
        var catalog = ActionFixture.catalog(items, parents: ["child": "parent"])
        catalog.completionStates?["older"] = .init(repeating: false, past: true, modified: nil)
        let project = ActionFixture.facet.id
        func index(_ enabled: Bool, preferences: PlanPreferences = .init(),
                   customer: OmniCustomerScope? = nil) throws -> Index {
            try Index(items: items, catalog: catalog, preferences: preferences, documents: [project: [f.key]],
                      customer: customer, enabled: enabled, shelves: [])
        }
        let visible = try index(true)
        #expect(visible.byDocument[f.key]?.map(\.role) == [.primary, .project])
        #expect(visible.members[project] == [items[0].id, items[1].id])
        #expect(try index(false).links.isEmpty)
        var settings = PlanPreferences()
        settings.workScope = .init(excludedProjects: [project])
        #expect(try index(true, preferences: settings).links.isEmpty)
        #expect(throws: Problem.self) { try index(true, customer: .init(folderID: "lost")) }
        catalog.completionStates?["parent"] = .init(repeating: false, past: true, modified: nil)
        #expect(try index(true).tasks.isEmpty)
    }
}
