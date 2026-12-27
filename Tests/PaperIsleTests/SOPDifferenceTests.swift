import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("SOP 三方核对与隐私", .serialized)
@MainActor
struct SOPDifferenceTests {
    private enum Sample {
        static let tree = "- 父项\n  - 子项"
        static let privateName = "不应展示的外部标题"
    }

    /// Synthetic prior receipts and a separate live snapshot. No writer, file
    /// operation or host query is available to the model being tested.
    private struct Input {
        let preview: SOPPreview
        var binding: SOPBinding?
        var items: [PlanItem]
        var parents: [String: String]
        var hidden = Set<String>()

        init(_ entry: Entry, prior: String, current: String) throws {
            let previous = try SOPOutline(prior)
            var history = [SOPBinding.Node](), byPosition = [Int: SOPBinding.Node]()
            var rows = [PlanItem](), edges = [String: String]()
            for (index, row) in previous.nodes.enumerated() {
                let remote = "task\(index)"
                var item = ActionFixture.item(remote)
                item.title = row.title
                let parent = row.parentID.flatMap { byPosition[$0] }
                edges[remote] = parent?.remote
                let digest = SOPBinding.digest(row.title)
                let link = SOPBinding.Node(id: UUID(), parent: parent?.id, remote: remote,
                                           instance: item.reviewIdentity, position: row.id,
                                           edition: previous.edition, source: digest, external: digest,
                                           heading: row.kind == .heading)
                history.append(link)
                byPosition[row.id] = link
                rows.append(item)
            }
            var document = entry.doc
            document.body = current
            let edited = Entry(library: entry.library, mode: entry.mode, doc: document)
            let projects = try SOPProjects(items: rows, catalog: ActionFixture.catalog(rows, parents: edges),
                                           work: .init(), customer: nil, inspecting: true)
            preview = try SOPPreview(source: SOPSource(edited), outline: SOPOutline(current, inspecting: true),
                                     projects: projects, customer: nil, version: UUID(), permit: .init())
            binding = SOPBinding(id: UUID(), key: entry.id, project: ActionFixture.facet.id,
                                 folders: [], nodes: history)
            items = rows
            parents = edges
        }

        func compare() throws -> [SOPDifference.Row] {
            var catalog = ActionFixture.catalog(items.filter { !$0.missing }, parents: parents)
            catalog.displayOnly = hidden
            return try SOPDifference(preview: preview, project: ActionFixture.facet.id,
                                     binding: binding, items: items, catalog: catalog).rows
        }
    }

    @Test func additionsReorderAndRemovalAreReadOnly() async throws {
        try await SOPFixture.run { model, entry in
            let before = model.plans.generation
            let old = "- 甲\n- 乙"
            let added = try Input(entry, prior: old, current: "- 乙\n- 新增\n- 甲").compare()
            #expect(added.map(\.status) == [.unchanged, .added, .unchanged])
            #expect(added.map(\.remote) == ["task1", nil, "task0"])
            #expect(added.map(\.line) == [1, 2, 3])
            let removed = try Input(entry, prior: old, current: "- 乙").compare()
            #expect(removed.map(\.status) == [.unchanged, .removed])
            #expect(removed.last?.original == nil && removed.last?.external == "甲")
            #expect(model.plans.generation == before && model.plans.items.isEmpty)
            #expect(try SOPJournal(home: model.files.home).read().bindings.isEmpty)
        }
    }

    @Test func possibleRenameIsOnlyADisplayCandidate() async throws {
        try await SOPFixture.run { _, entry in
            var input = try Input(entry, prior: Sample.tree, current: "- 父项\n  - 新名称")
            let before = input.binding
            let first = try input.compare()
            #expect(first.map(\.status) == [.unchanged, .sourceChanged])
            #expect(first.last?.original == "新名称" && first.last?.external == "子项")
            #expect(first.last?.remote == nil)
            input.items[1].title = "外部新名称"
            let conflict = try input.compare()
            #expect(conflict.last?.status == .conflict && conflict.last?.remote == nil)
            #expect(conflict.last?.external == "外部新名称" && input.binding == before)
            var external = try Input(entry, prior: Sample.tree, current: Sample.tree)
            external.items[1].title = "外部新名称"
            #expect(try external.compare().last?.status == .externalChanged)
        }
    }

    @Test func duplicatesAndMovesAreNeverAutomaticAdditions() async throws {
        try await SOPFixture.run { _, entry in
            let duplicate = try Input(entry, prior: "- 同名\n- 同名", current: "- 同名").compare()
            #expect(duplicate.first?.status == .ambiguous && duplicate.first?.remote == nil)
            #expect(!duplicate.contains { $0.status == .added || $0.status == .sourceChanged })
            let moved = try Input(entry, prior: "- 甲\n  - 事项\n- 乙", current: "- 甲\n- 乙\n  - 事项").compare()
            #expect(moved.first { $0.line == 3 }?.status == .ambiguous)
            #expect(!moved.contains { $0.status == .added })
        }
    }

    @Test func checkedParentDoesNotRemoveOrCompleteChildren() async throws {
        try await SOPFixture.run { _, entry in
            var input = try Input(entry, prior: Sample.tree, current: "- [x] 父项\n  - 子项")
            let checked = try input.compare()
            #expect(checked.map(\.status) == [.completion, .skipped])
            #expect(checked.first?.sourceDone == true && checked.first?.externalDone == false)
            #expect(checked.last?.sourceDone == false && checked.last?.externalDone == false)
            input.items[0].status = .done
            #expect(try input.compare().first?.status == .unchanged)
            var external = try Input(entry, prior: Sample.tree, current: Sample.tree)
            external.items[1].status = .done
            let row = try #require(external.compare().last)
            #expect(row.status == .completion && row.sourceDone == false && row.externalDone == true)
            input.binding = nil
            #expect(try input.compare().allSatisfy { $0.status == .skipped })
        }
    }

    @Test func invalidIdentityOrParentHidesTheWholeAffectedBranch() async throws {
        try await SOPFixture.run { _, entry in
            var input = try Input(entry, prior: Sample.tree, current: Sample.tree + "\n  - 新增")
            input.items[0].title = Sample.privateName
            input.items[1].title = Sample.privateName
            let original = input
            input.items[0].reviewID = UUID()
            let stale = try input.compare()
            #expect(stale.map(\.status) == [.missing, .missing, .ambiguous])
            #expect(stale.allSatisfy { $0.external == nil && $0.remote == nil && $0.externalDone == nil })
            input = original
            input.hidden.insert("task0")
            #expect(try input.compare().allSatisfy { $0.external == nil })
            input = original
            input.parents = [:]
            #expect(try input.compare()[1].external == nil)
            input.items[1].missing = true
            #expect(try input.compare()[1].status == .missing)
            input.items[1].missing = false
            input.items[1].project = PlanFacet(id: "empty", path: ActionFixture.facet.path)
            let moved = try input.compare()[1]
            #expect(moved.status == .missing && moved.external == nil && moved.remote == nil)
        }
    }

    @Test func scopeChangesAndRevocationFailClosed() async throws {
        try await SOPFixture.run { _, entry in
            var input = try Input(entry, prior: Sample.tree, current: Sample.tree)
            let binding = try #require(input.binding)
            input.binding = SOPBinding(id: binding.id, key: binding.key, project: binding.project,
                                       folders: ["other"], nodes: binding.nodes)
            #expect(throws: Problem.self) { try input.compare() }
            input.binding = binding
            input.preview.permit.invalidate()
            #expect(throws: Problem.self) { try input.compare() }
        }
    }
}
