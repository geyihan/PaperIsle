import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("SOP 万项快照与增量容量", .serialized)
@MainActor
struct SOPPerformanceTests {
    private static let priorCount = PlanPolicy.maxDepth - 1

    /// The last level is new. All remaining steps are independent new roots.
    private static func outline(_ entry: Entry) throws -> (SOPSource, SOPOutline) {
        let lines = (0..<SOPOutline.Policy.limit).map { index -> String in
            let depth = index < PlanPolicy.maxDepth ? index : .zero
            let title = index < priorCount ? "row\(index)" : "new\(index)"
            return String(repeating: "\t", count: depth) + "- " + title
        }
        var document = entry.doc
        document.body = lines.joined(separator: "\n")
        let edited = Entry(library: entry.library, mode: entry.mode, doc: document)
        return try (SOPSource(edited), SOPOutline(document.body, inspecting: true))
    }

    @Test func fullSnapshotAllowsInspectionButReservesOnlyNewSteps() async throws {
        try await SOPFixture.run { model, entry in
            let generation = model.plans.generation
            let (source, outline) = try Self.outline(entry)
            let project = SOPFixture.project
            let items = (0..<PlanPolicy.maxRemote).map { ActionFixture.item("row\($0)") }
            var history = [SOPBinding.Node](), parents = [String: String]()
            for (node, item) in zip(outline.nodes.prefix(Self.priorCount), items) {
                let digest = SOPBinding.digest(node.title)
                let parent = history.last
                parents[item.title] = parent?.remote
                history.append(.init(id: UUID(), parent: parent?.id, remote: item.title,
                                     instance: item.reviewIdentity, position: node.id, edition: outline.edition,
                                     source: digest, external: digest, heading: false))
            }
            let binding = SOPBinding(id: UUID(), key: entry.id, project: project, folders: [], nodes: history)
            func inspect(_ rows: [PlanItem], _ catalog: OmniCatalog) throws -> SOPPreview {
                let projects = try SOPProjects(items: rows, catalog: catalog, work: .init(),
                                               customer: nil, inspecting: true)
                return SOPPreview(source: source, outline: outline, projects: projects,
                                  customer: nil, version: generation, permit: .init())
            }
            let catalog = ActionFixture.catalog(items, parents: parents)
            let full = try inspect(items, catalog)
            #expect(full.projects.writable && full.projects.capacity == .zero)
            let difference = try SOPDifference(preview: full, project: project, binding: binding,
                                               items: items, catalog: catalog)
            #expect(difference.rows.count == SOPOutline.Policy.limit)
            #expect(difference.rows.prefix(Self.priorCount).allSatisfy { $0.status == .unchanged })
            #expect(difference.rows.dropFirst(Self.priorCount).allSatisfy { $0.status == .added && $0.remote == nil })
            let chain = Set(outline.nodes.prefix(PlanPolicy.maxDepth).map(\.id))
            do {
                _ = try SOPSelection(preview: full, project: project, selection: chain, binding: binding)
                Issue.record("满库时不得创建新步骤")
            } catch let error as Problem {
                #expect(error.message == PlanArchivePolicy.full.message)
            }

            let rows = Array(items.dropLast())
            let spare = try inspect(rows, ActionFixture.catalog(rows, parents: parents))
            #expect(spare.projects.capacity == 1)
            let accepted = try SOPSelection(preview: spare, project: project, selection: chain, binding: binding)
            #expect(accepted.reused.count == Self.priorCount)
            #expect(accepted.additions.map(\.depth) == [PlanPolicy.maxDepth - 1])
            let all = Set(outline.nodes.map(\.id))
            #expect(throws: Problem.self) {
                try SOPSelection(preview: spare, project: project, selection: all, binding: binding)
            }
            #expect(model.plans.generation == generation && model.plans.items.isEmpty)
        }
    }
}
