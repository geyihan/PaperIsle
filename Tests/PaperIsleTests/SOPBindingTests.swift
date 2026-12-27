import CryptoKit
import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("SOP 长期配对与基线校验")
struct SOPBindingTests {
    private enum Sample {
        static let body = "# 示例来源\n- 核对标题"
        static let title = "核对标题"
        static let edition = SOPBinding.edition(body)
        static let source = SOPBinding.digest(title)
        static let external = SOPBinding.digest("外部标题")
        static let project = "sampleProject"
        static let folders = ["childFolder", "parentFolder"]
        static let invalid = Data(repeating: .zero, count: SHA256.byteCount - 1)
    }

    private func node(_ remote: String, id: UUID = UUID(), parent: UUID? = nil,
                      instance: UUID = UUID(), position: Int = .zero, edition: Data = Sample.edition,
                      source: Data = Sample.source, external: Data = Sample.external,
                      heading: Bool = false) -> SOPBinding.Node {
        .init(id: id, parent: parent, remote: remote, instance: instance, position: position,
              edition: edition, source: source, external: external, heading: heading)
    }

    private func binding(_ nodes: [SOPBinding.Node], id: UUID = UUID(),
                         key: EntryKey = .init(library: UUID(), document: UUID()),
                         project: String = Sample.project, folders: [String] = Sample.folders) -> SOPBinding {
        .init(id: id, key: key, project: project, folders: folders, nodes: nodes)
    }

    @Test func normalizedDigestsAndRoundTripKeepOnlyStableReferences() throws {
        #expect(SOPBinding.digest("e\u{301}") == Data(SHA256.hash(data: Data("é".utf8))))
        #expect(SOPBinding.edition("e\u{301}") != SOPBinding.edition("é"))
        #expect(SOPBinding.digest("A") != SOPBinding.digest("a"))
        #expect(SOPBinding.digest("x ") != SOPBinding.digest("x"))
        let root = node("root", heading: true)
        let first = node("step", parent: root.id, position: 10)
        let later = node("later", parent: root.id, position: 10, edition: SOPBinding.edition("改版"))
        let original = binding([root, first, later])
        try original.validate()
        let data = try JSONEncoder().encode(original)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains(Sample.title) && !text.contains("示例来源") && !text.contains("外部标题"))
        let saved = try JSONDecoder().decode(SOPBinding.self, from: data)
        try saved.validate()
        #expect(saved == original && first.source != first.external)
        try SOPBinding.validate([])
    }

    @Test func rejectsMalformedDestinationsDigestsAndAnchors() {
        let root = node("root")
        for id in ["", "remote.2", "bad/id", "x\n", String(repeating: "a", count: TaskLinkPolicy.maxID + 1)] {
            #expect(throws: Problem.self) { try binding([node(id)]).validate() }
            #expect(throws: Problem.self) { try binding([root], project: id).validate() }
            #expect(throws: Problem.self) { try binding([root], folders: [id]).validate() }
        }
        let tooDeep = (0..<PlanPolicy.maxDepth).map { "folder\($0)" }
        let bad = [binding([]), binding([root], folders: ["folder", "folder"]),
                   binding([root], folders: tooDeep), binding([node("a", position: -1)]),
                   binding([node("a", position: Policy.maxRecord)]),
                   binding([node("a", edition: Sample.invalid)]), binding([node("a", source: Sample.invalid)]),
                   binding([node("a", external: Sample.invalid)]), binding([root, node("other")])]
        for value in bad {
            #expect(throws: Problem.self) { try value.validate() }
        }
    }

    @Test func archiveRejectsAliasedSourcesReceiptsAndInstances() throws {
        let a = node("first")
        let original = binding([a])
        let other = node("second")
        try SOPBinding.validate([original, binding([other], key: original.key, project: "otherProject")])
        try SOPBinding.validate([original, binding([other])])
        for duplicate in [binding([other], id: original.id), binding([other], key: original.key),
                          binding([node(a.remote)]), binding([node("b", id: a.id)]),
                          binding([node("b", instance: a.instance)]), binding([node("b", parent: a.id)])] {
            #expect(throws: Problem.self) { try SOPBinding.validate([original, duplicate]) }
        }
    }

    @Test func parentChainMustBeTopologicalAndBounded() throws {
        let root = node("root")
        let child = node("child", parent: root.id, position: 1)
        let id = UUID()
        #expect(throws: Problem.self) { try binding([child, root]).validate() }
        #expect(throws: Problem.self) { try binding([node("cycle", id: id, parent: id)]).validate() }
        #expect(throws: Problem.self) {
            try binding([root, node("heading", parent: root.id, position: 1, heading: true)]).validate()
        }
        let later = node("later", position: 2)
        #expect(throws: Problem.self) {
            try binding([later, node("earlier", parent: later.id, position: 1)]).validate()
        }
        var chain = [SOPBinding.Node]()
        for depth in 0...PlanPolicy.maxDepth {
            chain.append(node("row\(depth)", parent: chain.last?.id, position: depth))
        }
        try binding(Array(chain.dropLast())).validate()
        #expect(throws: Problem.self) { try binding(chain).validate() }
    }

    @Test func totalNodeBudgetIsSharedByEveryBinding() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { node("row\($0)", position: $0) }
        let full = binding(rows)
        try full.validate()
        let another = binding([node("more")])
        #expect(throws: Problem.self) { try SOPBinding.validate([full, another]) }
    }
}
