import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct DailyRecommendationsTests {
    typealias F = ActionFixture

    @Test func stableAndFiltered() throws {
        var rows = (0..<10).map { F.item("task\($0)") }
        for i in rows.indices { rows[i].due = F.now }
        var catalog = F.catalog(rows)
        catalog.taskMeta?["task0"] = .init(availability: .blocked)
        catalog.taskMeta?["task1"] = .init(deferDate: F.now.addingTimeInterval(80))
        let snapshot = try ActionSnapshot(items: rows, catalog: catalog, now: F.now)
        var values = ActionPreferences.Values()
        let scope = Set(rows.dropLast().map(\.id))
        func rank() throws -> [DailyRecommendations.Pick] {
            try DailyRecommendations(snapshot: snapshot, selected: scope, values: values).picks
        }
        #expect(try rank().map(\.id) == Array(rows[2...6].map(\.id)))
        try values.choose(.focus, item: rows[8], now: F.now)
        try values.choose(.ignore, item: rows[2], now: F.now)
        let picks = try rank()
        #expect(picks.first?.id == rows[8].id && picks.first?.focused == true)
        #expect(!picks.contains { $0.id == rows[2].id || $0.id == rows[9].id })
        #expect(picks.allSatisfy { (1...2).contains($0.reasons.count) })
        #expect(try JSONDecoder().decode(ActionPreferences.Values.self, from: JSONEncoder().encode(values)) == values)
        #expect(!values.current(on: F.now.addingTimeInterval(86400)))
    }

    @Test func selectedDocumentEvidence() throws {
        let doc = Document(title: "关联", body: "", modified: F.now)
        let other = Document(title: "范围外", body: "", modified: F.now)
        let library = Library(id: UUID(), name: "本机", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: [doc, other])
        let key = EntryKey(library: library.id, document: doc.id)
        let hidden = EntryKey(library: library.id, document: other.id)
        var item = PlanItem(title: "本机", key: key)
        item.due = F.now
        let background = PlanItem(title: "范围外", key: hidden)
        let snapshot = try ActionSnapshot(items: [item, background], catalog: nil, now: F.now)
        let shelf = Shelf(library: library, mode: .readOnly)
        let index = LibraryIndex(library)
        func inspect(_ mounts: [Shelf]) throws -> DailyRecommendations.Updates {
            try .init(snapshot: snapshot, selected: [item.id], documents: [:], shelves: mounts, indexes: [library.id:index])
        }
        let updates = try inspect([shelf])
        #expect(updates.known == [key] && updates.recent == [key])
        #expect(try inspect([]).known.isEmpty)
        let replacement = Library(id: library.id, name: "新版本", revision: UUID(), root: library.root, documents: [other, doc])
        #expect(try inspect([Shelf(library: replacement, mode: .local)]).known.isEmpty)
        func score(_ known: Set<EntryKey>) throws -> Int? {
            try DailyRecommendations(snapshot: snapshot, selected: [item.id], values: .init(), known: known).picks.first?.score
        }
        #expect(try score([]) == score([hidden]))
        let unknown = try #require(try score([]))
        let inactive = try #require(try score([key]))
        #expect(unknown > inactive)
    }

    @Test func evidence() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        let row = PlanItem(title: "本地", key: key)
        let other = PlanItem(title: "普通")
        let snapshot = try ActionSnapshot(items: [other, row], catalog: nil, now: F.now)
        let result = try DailyRecommendations(snapshot: snapshot, selected: [row.id, other.id], values: .init(), recent: [key])
        #expect(result.picks.map(\.id) == [row.id])
        var values = ActionPreferences.Values()
        var instance = F.item("series")
        instance.reviewID = UUID()
        try values.choose(.ignore, item: instance, now: F.now)
        #expect(values.ignored.contains(instance.reviewIdentity))
        #expect(!values.ignored.contains(instance.id))
    }
}
