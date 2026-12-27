import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("SOP 旧版记录安全归档", .serialized)
@MainActor
struct SOPLegacyRetirementTests {
    private typealias Host = SOPDispatchTests.Host
    private enum Phase: String, Sendable { case ready, reserved, received }

    /// The old source no longer exists. Encode only v1 fields, independent of
    /// subsequent changes to SOPRun's encoder and the current archive schema.
    private func install(_ phase: Phase, preview: SOPPreview, journal: SOPJournal) throws -> SOPRun {
        let seed = try SOPRun(preview: preview, project: SOPFixture.project,
                              selection: Set(preview.outline.nodes.map(\.id)))
        let key = EntryKey(library: seed.key.library, document: UUID())
        let confirmed = ["root", "first"]
        var record: [String: Any] = [
            "id": seed.id.uuidString, "project": seed.project, "digest": seed.digest.base64EncodedString(),
            "key": try JSONSerialization.jsonObject(with: JSONEncoder().encode(key)),
            "steps": try JSONSerialization.jsonObject(with: JSONEncoder().encode(seed.steps)),
            "confirmed": confirmed, "instances": confirmed.map { _ in UUID().uuidString }
        ]
        if phase != .ready {
            var pending: [String: Any] = ["token": UUID().uuidString, "version": preview.version.uuidString,
                                          "reservedAt": Date.now.timeIntervalSinceReferenceDate]
            if phase == .received { pending["receipt"] = "nested" }
            record["pending"] = pending
        }
        let archive: [String: Any] = ["schema": SOPJournal.Policy.legacy, "revision": UUID().uuidString,
                                      "phase": phase.rawValue, "run": record]
        let url = journal.home.appending(path: SOPJournal.Policy.file)
        try JSONSerialization.data(withJSONObject: archive).write(to: url, options: .atomic)
        let old = try #require(journal.read().run)
        try #require(old.confirmed == confirmed && old.lineage == nil)
        return old
    }

    private func perform(_ action: SOPSession.Action, in session: SOPSession) async throws {
        let job = try #require(session.start(action))
        await job.value
    }

    @Test func explicitFinishWithoutSourcePreservesReceiptsAcrossNextOperation() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let old = try install(.ready, preview: preview, journal: host.journal)
            let session = SOPSession(model: model, customer: nil, writer: host.writer("{}"), reader: host.reader())
            session.open()
            defer { session.cancel() }
            try await perform(.resume, in: session)
            #expect(session.review == nil && session.problem != nil && session.mayFinish)
            let before = try host.journal.read()
            #expect(before.run == old && before.retired == nil)
            #expect(throws: (any Error).self) { try host.journal.close(before) }
            try await perform(.finish(old.id), in: session)
            #expect(session.problem == nil)
            let closed = try SOPJournal(home: model.files.home).read()
            #expect(closed.retired?.confirmed == old.confirmed)
            #expect(closed.retired == old)
            #expect(closed.run == nil && closed.bindings.isEmpty)
            for (remote, instance) in zip(old.confirmed, old.instances) {
                #expect(!closed.available(remote, UUID()))
                #expect(!closed.available("other", instance))
                #expect(old.allowsAdoption(remote, instance: instance, key: old.key, project: old.project))
                #expect(!old.allowsAdoption(remote, instance: instance, key: entry.id, project: old.project))
                #expect(!old.allowsAdoption(remote, instance: instance, key: old.key, project: "other"))
                #expect(!old.allowsAdoption(remote, instance: UUID(), key: old.key, project: old.project))
                #expect(!old.allowsAdoption("other", instance: instance, key: old.key, project: old.project))
            }

            try await perform(.choose(entry), in: session)
            let review = try #require(session.review)
            try await perform(.begin(review.id, [SOPFixture.project], Set(review.nodes.map(\.id))), in: session)
            let restarted = try SOPJournal(home: model.files.home).read()
            let next = try #require(restarted.run)
            #expect(next.id != old.id && next.key == entry.id && next.confirmed.isEmpty)
            #expect(restarted.retired == closed.retired && restarted.bindings.isEmpty)
            #expect(host.history.isEmpty && model.plans.items.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func unresolvedStepRejectsFinishWithOrWithoutReceipt(received: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let old = try install(received ? .received : .reserved, preview: preview, journal: host.journal)
            let before = try host.journal.read()
            try #require(old.pending != nil && before.retired == nil)
            let session = SOPSession(model: model, customer: nil, writer: host.writer("{}"), reader: host.reader())
            session.open()
            defer { session.cancel() }
            try await perform(.finish(old.id), in: session)
            #expect(session.problem != nil)
            #expect(throws: (any Error).self) { try host.journal.close(before, archiveLegacy: true) }
            #expect(try SOPJournal(home: model.files.home).read() == before)
            #expect(host.history.isEmpty && model.plans.items.isEmpty)
        }
    }
}
