import Foundation
import Testing
@testable import PaperIsle

@Suite(.serialized)
@MainActor
struct SOPHistoryGuardTests {
    @Test func reserveRoomForReceiptsBeforeReachingTheFileLimit() throws {
        typealias Policy = SOPJournal.Policy
        let nodes = SOPOutline.Policy.limit
        let maxBytes = Policy.maxBytes - Policy.headerBytes - Policy.bindingBytes * nodes
        try Policy.checkSpace(bytes: maxBytes, nodes: nodes)
        #expect(throws: (any Error).self) { try Policy.checkSpace(bytes: maxBytes + 1, nodes: nodes) }
        #expect(throws: (any Error).self) { try Policy.checkSpace(bytes: 0, nodes: .max) }
    }

    @Test func combiningAnEarlierRunWithLaterBindingsCannotReplay() async throws {
        try await SOPFixture.run { model, entry in
            let host = SOPDispatchTests.Host(model.files.home)
            let journal = host.journal
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let original = try journal.read()
            let state = try journal.begin(original, preview: preview, project: SOPFixture.project,
                                          selection: Set(preview.outline.nodes.prefix(2).map(\.id)), model: model)
            try journal.checkCurrent(state)
            #expect(throws: (any Error).self) { try journal.checkCurrent(original) }
            let url = journal.home.appending(path: SOPJournal.Policy.file)
            var archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let sent = try await SOPDispatch.submit(state, preview: preview, model: model,
                                                     writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            let closed = try journal.close(sent)
            archive["bindings"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(closed.bindings))
            let hybrid = try JSONSerialization.data(withJSONObject: archive)
            try hybrid.write(to: url, options: .atomic)
            #expect(throws: (any Error).self) { try journal.read() }
            #expect(throws: (any Error).self) { try journal.checkCurrent(closed) }
            #expect(try Data(contentsOf: url) == hybrid)
        }
    }

    @Test func previouslyLinkedReceiptCannotConsumeAnotherReservation() async throws {
        try await SOPFixture.run { model, entry in
            let host = SOPDispatchTests.Host(model.files.home), project = SOPFixture.project
            let journal = host.journal
            let source = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let initial = try journal.begin(journal.read(), preview: source, project: project,
                                            selection: Set(source.outline.nodes.prefix(2).map(\.id)), model: model)
            let root = try await SOPDispatch.submit(initial, preview: source, model: model,
                                                     writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let first = try await SOPDispatch.submit(root, preview: fresh, model: model,
                                                      writer: host.writer(#"{"id":"first"}"#), reader: host.reader(2))
            let closed = try journal.close(first)
            let next = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let offsets = next.outline.nodes.map(\.id)
            let last = try #require(offsets.last)
            let heading = try #require(offsets.first)
            let state = try journal.begin(closed, preview: next, project: project,
                                          selection: [heading, last], model: model)
            let reserved = try journal.reserve(state, preview: next, model: model)
            let received = try journal.record("first", for: reserved)
            #expect(throws: (any Error).self) { try journal.confirm("first", instance: UUID(), for: received) }
            #expect(try journal.read() == received)
            #expect(throws: (any Error).self) { try journal.close(received) }
        }
    }

    @Test func laterAppendFromAnotherEditionInvalidatesAnEarlierSelection() async throws {
        try await SOPFixture.run { model, entry in
            let host = SOPDispatchTests.Host(model.files.home), project = SOPFixture.project
            let journal = host.journal
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let steps = Set(preview.outline.nodes.prefix(2).map(\.id))
            let initial = try journal.begin(journal.read(), preview: preview, project: project,
                                            selection: steps, model: model)
            let root = try await SOPDispatch.submit(initial, preview: preview, model: model,
                                                     writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            let closed = try journal.close(root)
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let resumed = try journal.begin(closed, preview: fresh, project: project, selection: steps, model: model)
            #expect(try journal.read() == resumed)
            var binding = try #require(closed.binding(entry.id, project))
            let first = try #require(binding.nodes.first)
            let title = SOPBinding.digest("复核")
            binding.nodes.append(.init(id: UUID(), parent: first.id, remote: "alreadyCreated", instance: UUID(),
                                       position: first.position, edition: SOPBinding.edition("另一版"),
                                       source: title, external: title, heading: false))
            try binding.validate()
            let url = journal.home.appending(path: SOPJournal.Policy.file)
            var archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            archive["bindings"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([binding]))
            let hybrid = try JSONSerialization.data(withJSONObject: archive)
            try hybrid.write(to: url, options: .atomic)
            #expect(throws: (any Error).self) { try journal.read() }
            #expect(try Data(contentsOf: url) == hybrid)
            #expect(host.history == ["交付@-", "read@root"])
        }
    }
}
