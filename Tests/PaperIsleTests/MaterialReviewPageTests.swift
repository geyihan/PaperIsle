import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct MaterialReviewPageTests {
    typealias Index = MaterialReviewIndex
    typealias Page = MaterialReviewPage

    @Test func sharedComputationIndependentDecisions() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let old = f.entry("甲"), new = f.entry("乙")
        let items = ["a", "b", "c"].map { PlanItem(title: $0, key: f.key) }
        let index = try Index(items: items, shelves: [Shelf(library: new.library, mode: .readOnly)])
        func journal() throws -> MaterialReviewJournal { try MaterialReviewJournal(home: f.home) }
        for link in index.links.prefix(2) {
            let j = try journal()
            try j.publish(j.prepare(.confirm(link, old, keepText: false)), home: f.home)
        }
        let page = try Page(index: index, journal: journal(), limit: 100)
        #expect(page.rows.map(\.state) == [.changed, .changed, .untracked])
        #expect(page.affected == Set(items.prefix(2).map(\.id)))
        #expect(try Page(index: index, journal: journal(), limit: 1).rows.map(\.state) == [.limited, .limited, .untracked])
        let j = try journal()
        try j.publish(j.prepare(.confirm(index.links[0], new, keepText: false)), home: f.home)
        #expect(try Page(index: index, journal: journal()).rows.map(\.state) == [.current, .changed, .untracked])
        let hidden = try Page(index: Index(items: items, shelves: []), journal: journal())
        #expect(hidden.rows.allSatisfy { $0.state == .unavailable && $0.baseline == nil })
    }

    @Test func largeProjectCountsDistinctImpactsWithoutExpansion() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var items = (0..<10_000).map { ActionFixture.item("t\($0)") }
        items[0].key = f.key
        let e = f.entry("更新")
        let index = try Index(items: items, catalog: ActionFixture.catalog(items),
            documents: [ActionFixture.facet.id: [f.key]], enabled: true, shelves: [Shelf(library: e.library, mode: e.mode)])
        for link in index.links {
            let j = try MaterialReviewJournal(home: f.home)
            try j.publish(j.prepare(.confirm(link, f.entry("旧版"), keepText: false)), home: f.home)
        }
        let page = try Page(index: index, journal: MaterialReviewJournal(home: f.home))
        #expect(page.changed.count == 2)
        #expect(page.affected.count == items.count)
        #expect(page.rows.count == 2)
    }

    @Test func cancellation() async {
        let worker = Task { try await Page.background { try Task.checkCancellation() } }
        worker.cancel()
        await #expect(throws: CancellationError.self) { try await worker.value }
    }
}

extension MaterialReviewPageTests {
    @Test func reassignmentKeepsFollowUpIdentityButNotTrackingPermission() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        var item = PlanItem(title: "校对", key: f.key)
        func preview(_ item: PlanItem, mode: AccessMode) throws -> PlanItem {
            let entry = f.entry("原版")
            let old = Entry(library: entry.library, mode: mode, doc: entry.doc)
            let shelf = Shelf(library: f.entry("已更新").library, mode: mode)
            let index = try Index(items: [item], shelves: [shelf])
            let link = try #require(index.links.first)
            let journal = try MaterialReviewJournal(home: f.home)
            #expect(try Page(index: index, journal: journal).rows.first?.state == .untracked)
            try journal.publish(journal.prepare(.confirm(link, old, keepText: false)), home: f.home)
            let page = try Page(index: index, journal: MaterialReviewJournal(home: f.home))
            return try page.reviewTask(for: link)
        }
        let original = try preview(item, mode: .readOnly)
        #expect(try preview(item, mode: .editor).id == original.id)
        item.key = nil
        try item.appendMaterials([.init(key: f.key, anchor: nil)])
        #expect(try preview(item, mode: .editor).id == original.id)
        item.id = UUID()
        #expect(try preview(item, mode: .editor).id != original.id)
    }
}
