import Foundation
import Testing
@testable import PaperIsle

@Suite("SOP 跨版来源身份匹配")
struct SOPMatchingTests {
    private enum Example {
        static let duplicate = "# 交付\n- 复核\n- 复核"
        static let original = "# 交付\n- 整理\n  - 校验\n- 复核"
        static let repeated = "- 复核"
    }

    private func binding(_ text: String) throws -> SOPBinding {
        let edition = SOPBinding.edition(text)
        var history = [SOPBinding.Node]()
        var ids = [Int: UUID]()
        for node in try SOPOutline(text).nodes {
            let id = UUID()
            ids[node.id] = id
            let title = SOPBinding.digest(node.title)
            history.append(.init(id: id, parent: node.parentID.flatMap { ids[$0] },
                                 remote: "remote\(node.id)", instance: UUID(), position: node.id,
                                 edition: edition, source: title, external: title, heading: node.kind == .heading))
        }
        return SOPBinding(id: UUID(), key: .init(library: UUID(), document: UUID()),
                          project: "work", folders: [], nodes: history)
    }

    private func match(_ binding: SOPBinding?, _ text: String) throws -> SOPMatching {
        try SOPMatching(binding: binding, nodes: SOPOutline(text).nodes, edition: SOPBinding.edition(text))
    }

    @Test func exactEditionAndParentKeepSameNamesDistinctEvenAfterPartialImport() throws {
        var history = try binding(Example.duplicate)
        let first = try match(nil, Example.duplicate)
        #expect(first.matched.isEmpty && first.removed.isEmpty && first.ambiguous.isEmpty)
        let full = try match(history, Example.duplicate)
        #expect(full.ambiguous.isEmpty && full.removed.isEmpty)
        for node in history.nodes { #expect(full.matched[node.position] == node) }
        let unselected = history.nodes.removeLast()
        let partial = try match(history, Example.duplicate)
        #expect(partial.matched.count == history.nodes.count && partial.matched[unselected.position] == nil)
        #expect(partial.ambiguous.isEmpty && partial.removed.isEmpty)
    }

    @Test func insertionAndReorderingPreserveStableParentAndChildIDs() throws {
        let history = try binding(Example.original)
        let edited = "说明\n# 交付\n- 新项\n- 复核\n- 整理\n  - 校验"
        let nodes = try SOPOutline(edited).nodes
        let result = try match(history, edited)
        #expect(result.ambiguous.isEmpty && result.removed.isEmpty)
        #expect(result.matched[nodes[1].id] == nil)
        #expect(nodes.compactMap { result.matched[$0.id] } ==
                [history.nodes[0], history.nodes[3], history.nodes[1], history.nodes[2]])
        let removal = try match(history, "# 交付\n- 整理\n  - 校验")
        #expect(removal.removed == [history.nodes[3]] && removal.ambiguous.isEmpty)
    }

    @Test func duplicateOnEitherSideCannotBeResolvedByLineOrderOrOffset() throws {
        let single = "# 交付\n- 复核"
        for (before, after) in [(Example.duplicate, single), (single, Example.duplicate),
                                (Example.duplicate, Example.duplicate + "\n")] {
            let history = try binding(before)
            let result = try match(history, after)
            let rows = try SOPOutline(after).nodes
            #expect(result.matched.count == 1 && result.matched[rows[0].id] == history.nodes[0])
            #expect(result.ambiguous == Set(rows.dropFirst().map(\.id)))
            #expect(result.removed == Array(history.nodes.dropFirst()))
        }
    }

    @Test func duplicateEvidenceIncludesSkippedSiblingsButNeverOtherParents() throws {
        let outline = try SOPOutline("# 甲\n- [x] 复核\n- 复核\n# 乙\n- 复核")
        let rows = outline.inspectionNodes
        try #require(rows.count == 5)
        #expect(SOPMatching.duplicatePositions(in: outline) == [rows[1].id, rows[2].id])
    }

    @Test func uncertainParentBlocksEveryDescendantButNotOtherBranches() throws {
        let history = try binding("# 甲\n- 资料\n  - 校验\n# 乙\n- 复核")
        let text = "# 甲\n- 改名\n  - 新项\n# 乙\n- 复核\n- 校验\n- 新增"
        let rows = try SOPOutline(text).nodes
        let result = try match(history, text)
        #expect(result.ambiguous == [rows[1].id, rows[2].id, rows[5].id])
        #expect(result.matched[rows[4].id] == history.nodes[4] && result.matched[rows[6].id] == nil)
        #expect(result.removed == [history.nodes[1], history.nodes[2]])
    }

    @Test func differentParentsMayHaveIdenticallyNamedChildrenButKindsCannotChange() throws {
        let history = try binding("# 甲\n- 复核\n# 乙\n- 复核")
        let text = "# 乙\n- 复核\n# 甲\n- 复核"
        let rows = try SOPOutline(text).nodes
        let result = try match(history, text)
        #expect(result.matched[rows[1].id] == history.nodes[3])
        #expect(result.matched[rows[3].id] == history.nodes[1])
        let changed = "- 甲\n  - 复核\n# 乙\n- 复核"
        let conflict = try match(history, changed)
        let changedRows = try SOPOutline(changed).nodes
        #expect(conflict.ambiguous == Set(changedRows.prefix(2).map(\.id)))
    }

    @Test func rawEditionDistinguishesEquivalentUnicodeWithDifferentOffsets() throws {
        let text = "# café\n- 复核\n- 复核"
        let edited = text.decomposedStringWithCanonicalMapping
        #expect(SOPBinding.edition(text) != SOPBinding.edition(edited))
        let result = try match(binding(text), edited)
        #expect(result.ambiguous.count == 2 && result.matched.count == 1)
    }

    @Test func appendedRowsMayUseOffsetsFromEarlierEditions() throws {
        let initial = "- 甲"
        let text = "- 乙\n- 甲"
        var history = try binding(initial)
        let inserted = try #require(binding(text).nodes.first)
        history.nodes.append(.init(id: inserted.id, parent: nil, remote: "second", instance: inserted.instance,
                                   position: inserted.position, edition: inserted.edition, source: inserted.source,
                                   external: inserted.external, heading: false))
        let result = try match(history, text)
        let current = try SOPOutline(text).nodes
        #expect(result.matched[current[0].id] == history.nodes[1])
        #expect(result.matched[current[1].id] == history.nodes[0])
        #expect(result.ambiguous.isEmpty && result.removed.isEmpty)
    }

    @Test func damagedAnchorsAndMalformedInputCannotProducePartialResults() throws {
        var history = try binding(Example.original)
        let rows = try SOPOutline(Example.original).nodes
        let edition = SOPBinding.edition(Example.original)
        let other = try SOPOutline("# 其它\n- 整理\n  - 校验\n- 复核").nodes
        let conflict = try SOPMatching(binding: history, nodes: other, edition: edition)
        #expect(conflict.matched.isEmpty && conflict.ambiguous.count == other.count)
        #expect(throws: (any Error).self) { try SOPMatching(binding: history, nodes: rows, edition: Data()) }
        for bad in [[rows[0], rows[0]], [rows[1]], [rows[0], rows[2]],
                    Array(repeating: rows[0], count: SOPOutline.Policy.limit + 1)] {
            #expect(throws: (any Error).self) { try SOPMatching(binding: history, nodes: bad, edition: edition) }
        }
        history.nodes.append(history.nodes[0])
        #expect(throws: (any Error).self) { try match(history, Example.original) }
    }

    @Test func maximumOutlineAndCancellation() async throws {
        let text = Array(repeating: Example.repeated, count: SOPOutline.Policy.limit).joined(separator: "\n")
        let history = try binding(text)
        #expect(try match(history, text).matched.count == SOPOutline.Policy.limit)
        let nodes = try SOPOutline(text).nodes
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try SOPMatching(binding: history, nodes: nodes, edition: SOPBinding.edition(text))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
