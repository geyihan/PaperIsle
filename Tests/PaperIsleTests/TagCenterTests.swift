import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct TagCenterTests {
    private let source = Library(id: UUID(), name: "资料", revision: UUID(),
                                 root: FileManager.default.temporaryDirectory,
                                 documents: [Document(title: "上线", body: "测试", tags: ["API", "Café"]),
                                             Document(title: "归档", body: "测试", tags: ["Api"]),
                                             Document(title: "归档", body: "测试", tags: ["其他标签"]),
                                             Document(title: "未整理", body: "测试")])

    @Test func filteringPreservesWholeLibraryCountsAndExcludesSource() async throws {
        let tags = LibraryIndex(source).tags
        let all = await TagList.filter(tags, query: "")
        #expect(all.matching.count == 3)
        #expect(all.matching.first?.name == "API" && all.matching.first?.count == 2)
        let partial = await TagList.filter(tags, query: " pi ")
        #expect(partial.matching.map(\.name) == ["API"])
        let target = await TagList.filter(tags, query: "CAFE\u{301}", excluding: "api")
        #expect(target.matching.map(\.name) == ["Café"])
        let hidden = await TagList.filter(tags, query: "api", excluding: "api")
        #expect(hidden.matching.isEmpty)
        let noSelf = await TagList.filter(tags, query: "", excluding: "api")
        #expect(noSelf.matching.count == 2 && !noSelf.matching.contains { $0.id == "api" })
        for query in ["\t", String(repeating: "a", count: Policy.maxQuery + 1),
                      String(repeating: "\u{301}", count: ReadingPolicy.maxQueryBytes)] {
            let rejected = await TagList.filter(tags, query: query)
            #expect(rejected.matching.isEmpty && rejected.error != nil)
        }
    }

    @Test func mergedSelectionRespectsLibraryAndDocumentIdentity() throws {
        let plan = try TagPlan(.renameTag("api", "其他标签"), in: source)
        let docs = source.documents.map { item in
            var modified = item
            modified.tags = plan.updates[item.id] ?? item.tags
            return modified
        }
        let merged = Library(id: source.id, name: source.name, revision: UUID(), root: source.root, documents: docs)
        let other = Library(id: UUID(), name: "另一库", revision: UUID(), root: source.root,
                            documents: [Document(title: "归档", body: "测试", tags: ["其他标签"])])
        let hits = Catalogue.entries(shelves: [.init(library: merged, mode: .local), .init(library: other, mode: .editor)],
                                     state: LocalState(), scope: .library(source.id), query: "", filter: .init(tag: "其他标签"))
        #expect(hits.count == 3)
        #expect(Set(hits.map(\.doc.id)) == Set(source.documents.prefix(3).map(\.id)))
        #expect(LibraryIndex(merged).tags.first?.count == 3)
    }
}
