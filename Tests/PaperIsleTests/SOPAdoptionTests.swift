import Foundation
import Testing
@testable import PaperIsle

@MainActor
@Suite("SOP 原有任务逐级认领", .serialized)
struct SOPAdoptionTests {
    @Test func linkRequiresCurrentProjectExactTaskAndVerifiedParent() async throws {
        try await SOPFixture.run { model, entry in
            let host = SOPDispatchTests.Host(model.files.home)
            let project = SOPFixture.project
            let items = ["root", "first"].map(ActionFixture.item)
            let catalog = ActionFixture.catalog(items, parents: ["first": "root"])
            let tasks = zip(["root", "first"], ["交付", "复核"]).map { id, name in
                OmniPlanRecord(id: id, title: name, project: ActionFixture.facet, tags: [],
                               planned: nil, due: nil, completed: nil, status: .open)
            }
            try model.plans.mergeSnapshot(.init(items: tasks, catalog: catalog), links: [])
            let session = SOPSession(model: model, customer: nil, writer: host.writer("{}"), reader: host.reader())
            session.open()
            defer { session.cancel() }
            @MainActor func run(_ action: SOPSession.Action) async throws -> SOPSession.Review {
                let job = try #require(session.start(action))
                await job.value
                return try #require(session.review)
            }
            let source = try await run(.choose(entry))
            let checked = try await run(.compare(source.id, project))
            let rows = try #require(checked.comparison?.difference.rows)
            #expect(!rows.isEmpty && rows.allSatisfy { $0.remote == nil })
            let journal = host.journal, prefix = TaskLinkPolicy.remotePrefix
            let initial = try journal.read()
            try #require(checked.nodes.count >= 2)
            for (index, link) in [(1, prefix + "first"), (0, prefix + "first"), (0, "root"), (0, prefix + "missing")] {
                await #expect(throws: (any Error).self) {
                    try await journal.adopt(initial, preview: checked.preview, project: project,
                                            position: checked.nodes[index].id, link: link, model: model)
                }
                #expect(try journal.read() == initial)
            }
            let first = try await run(.adopt(checked.id, project, checked.nodes[0].id, prefix + "root"))
            let next = try await run(.compare(first.id, project))
            let linked = try await run(.adopt(next.id, project, checked.nodes[1].id, prefix + "first"))
            let last = try await run(.compare(linked.id, project))
            let saved = try journal.read()
            #expect(saved.bindings.first?.nodes.map(\.remote) == ["root", "first"])
            #expect(saved.bindings.first?.nodes.last?.duplicate == true)
            #expect(last.comparison?.difference.rows.first?.status == .unchanged)
            #expect(host.history.isEmpty && saved.run == nil)
            await #expect(throws: (any Error).self) {
                try await journal.adopt(saved, preview: last.preview, project: project,
                                        position: checked.nodes[1].id, link: prefix + "first", model: model)
            }
        }
    }
}
