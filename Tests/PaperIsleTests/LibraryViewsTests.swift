import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct LibraryViewsTests {
    private func entries(_ documents: [Document], id: UUID = UUID()) -> [Entry] {
        let library = Library(id: id, name: "资料", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: documents)
        return documents.map { Entry(library: library, mode: .readOnly, doc: $0) }
    }

    @Test func graphResolvesOnlyDistinctDirectedReferencesInThisScopeAndLibrary() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let source = Document(id: a, title: "甲", body: "", references: ["乙": b, "原名": b, "自引": a, "范围外": c])
        let target = Document(id: b, title: "已重命名", body: "", references: ["回链": a])
        let pair = entries([source, target])
        let others = entries([target, Document(id: c, title: "其他库", body: "")])
        let graph = LibraryGraphData(pair + others)
        let component = try #require(graph.components.first)
        #expect(graph.components.count == 1)
        #expect(component.nodes.map(\.id) == pair.map(\.id))
        #expect(component.edges == [.init(source: pair[0].id, target: pair[1].id),
                                    .init(source: pair[1].id, target: pair[0].id)])
        #expect(graph.isolated.map(\.id) == others.map(\.id))
        #expect(LibraryGraphData([pair[0]]).edges.isEmpty)
        #expect(LibraryGraphData([]).components.isEmpty)
    }

    @Test func graphSeparatesSharedCopiesAndRanksTheMostConnectedDocumentFirst() {
        let hub = UUID(), leaf = UUID()
        let docs = [Document(title: "第一篇", body: "", references: ["关联": hub]),
                    Document(id: hub, title: "关联", body: "", references: ["第二篇": leaf]),
                    Document(id: leaf, title: "第二篇", body: "")]
        let first = entries(docs), second = entries(docs)
        let data = LibraryGraphData(first + second)
        #expect(data.components.count == 2)
        #expect(data.components.compactMap { $0.nodes.first?.id } == [first[1].id, second[1].id])
        #expect(data.edges.allSatisfy { $0.source.library == $0.target.library })
        #expect(data.isolated.isEmpty)
    }

    @Test func graphBudgetsReportTruncationWithoutInventingEdges() {
        let ids = (0...LibraryGraphData.Limits.nodes).map { _ in UUID() }
        let documents = ids.map { id in
            let targets = ids.filter { $0 != id }
            return Document(id: id, title: id.uuidString, body: "",
                            references: Dictionary(uniqueKeysWithValues: targets.map { ($0.uuidString, $0) }))
        }
        let data = LibraryGraphData(entries(documents))
        #expect(data.total == documents.count)
        #expect(data.shown == LibraryGraphData.Limits.nodes)
        #expect(data.truncatedEdges)
        #expect(data.edges.count == LibraryGraphData.Limits.edges)
        #expect(data.edges.allSatisfy { $0.source.document != ids.last && $0.target.document != ids.last })
        #expect(Set(data.edges).count == data.edges.count)
    }

    @Test func graphLayoutKeepsAllLabelsInsideBoundsAndSeparate() throws {
        let library = UUID()
        let keys = (0..<LibraryGraphData.Limits.nodes).map { _ in EntryKey(library: library, document: UUID()) }
        let label = LibraryGraphLayout.node
        let triangle = LibraryGraphLayout(Array(keys.prefix(3)))
        let top = try #require(triangle.centers[keys[0]])
        for key in keys[1...2] {
            let base = try #require(triangle.centers[key])
            #expect(base.y - top.y > label.height)
        }
        for count in 0...keys.count {
            let graph = LibraryGraphLayout(Array(keys.prefix(count)))
            let bounds = CGRect(origin: .zero, size: graph.size)
            #expect(graph.centers.count == count)
            var placed = [CGRect]()
            for key in keys.prefix(count) {
                let centre = try #require(graph.centers[key])
                let rect = CGRect(x: centre.x - label.width / 2, y: centre.y - label.height / 2,
                                  width: label.width, height: label.height)
                #expect(bounds.contains(rect))
                #expect(!placed.contains { $0.intersects(rect) })
                placed.append(rect)
            }
        }
    }

    @Test func allViewModesRoundTripAndUnknownValuesAreRejected() throws {
        for mode in LibraryViewMode.allCases {
            let raw = try JSONEncoder().encode(mode)
            #expect(try JSONDecoder().decode(LibraryViewMode.self, from: raw) == mode)
            #expect(!mode.symbol.isEmpty)
        }
        let invalid = try JSONEncoder().encode("无效视图")
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(LibraryViewMode.self, from: invalid) }
    }
}
