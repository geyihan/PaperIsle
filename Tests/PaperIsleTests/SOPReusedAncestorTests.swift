import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("SOP 两级祖先复用", .serialized)
@MainActor
struct SOPReusedAncestorTests {
    @Test(arguments: [false, true])
    func addingGrandchildNeverResendsItsAncestors(parentMoved: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let host = SOPDispatchTests.Host(model.files.home)
            let journal = host.journal
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let ancestors = Set(preview.outline.nodes.prefix(2).map(\.id))
            let initial = try journal.begin(journal.read(), preview: preview, project: SOPFixture.project,
                                            selection: ancestors, model: model)
            let root = try await SOPDispatch.submit(initial, preview: preview, model: model,
                                                    writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let first = try await SOPDispatch.submit(root, preview: fresh, model: model,
                                                     writer: host.writer(#"{"id":"first"}"#), reader: host.reader(2))
            let closed = try journal.close(first)
            let binding = try #require(closed.binding(entry.id, SOPFixture.project))
            try #require(binding.nodes.map(\.remote) == ["root", "first"])
            let before = host.history
            #expect(before == ["交付@-", "read@root", "复核@root", "read@first"])

            if parentMoved {
                // Same names and IDs, but "first" is now a top-level task.
                let records = zip(binding.nodes, preview.outline.nodes).map { node, source in
                    OmniPlanRecord(id: node.remote, title: source.title, project: ActionFixture.facet,
                                   tags: [], planned: nil, due: nil, completed: nil, status: .open)
                }
                let catalog = ActionFixture.catalog(records.map { ActionFixture.item($0.id) })
                try model.plans.mergeSnapshot(.init(items: records, catalog: catalog), links: [])
            }
            let reopened = SOPJournal(home: model.files.home)
            let next = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let selection = Set(next.outline.nodes.prefix(3).map(\.id))
            if parentMoved {
                #expect(throws: (any Error).self) {
                    try reopened.begin(closed, preview: next, project: SOPFixture.project,
                                       selection: selection, model: model)
                }
                #expect(try reopened.read() == closed)
                #expect(host.history == before)
                return
            }

            let resumed = try reopened.begin(reopened.read(), preview: next, project: SOPFixture.project,
                                             selection: selection, model: model)
            let run = try #require(resumed.run)
            #expect(run.confirmed == binding.nodes.map(\.remote))
            #expect(run.instances == binding.nodes.map(\.instance))
            #expect(run.next?.parent == binding.nodes.last?.position)
            #expect(host.history == before)
            let result = try await SOPDispatch.submit(resumed, preview: next, model: model,
                                                      writer: host.writer(#"{"id":"nested"}"#), reader: host.reader(3))
            #expect(result.run?.complete == true)
            let saved = try reopened.close(result)
            #expect(saved.run == nil && saved.bindings.count == 1)
            let merged = try #require(saved.binding(entry.id, SOPFixture.project))
            #expect(merged.id == binding.id)
            #expect(Array(merged.nodes.prefix(binding.nodes.count)) == binding.nodes)
            #expect(merged.nodes.map(\.remote) == ["root", "first", "nested"])
            #expect(merged.nodes.last?.parent == binding.nodes.last?.id)
            #expect(try journal.read() == saved)
            #expect(host.history == before + ["确认@first", "read@nested"])
        }
    }
}
