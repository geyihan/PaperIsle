import Foundation
import os
import Testing
@testable import PaperIsle

@Suite("SOP 排队撤销与发送边界", .serialized)
@MainActor
struct SOPQueueTests {
    private enum Sample {
        static let timeout = DispatchTimeInterval.seconds(10)
        static let receipt = #"{"id":"root"}"#
    }

    private func begin(_ model: Workspace, _ entry: Entry) async throws
        -> (SOPDispatchTests.Host, SOPJournal.Snapshot, SOPPreview) {
        let host = SOPDispatchTests.Host(model.files.home)
        let view = try await SOPPreview.prepare(entry, in: model, customer: nil)
        let state = try host.journal.begin(host.journal.read(), preview: view, project: SOPFixture.project,
                                           selection: Set(view.outline.nodes.map(\.id)), model: model)
        return (host, state, view)
    }

    @Test func cancellationOnLaneReleasesReservationWithoutCallingTransport() async throws {
        try await SOPFixture.run { model, entry in
            let (host, state, view) = try await begin(model, entry)
            let ready = AsyncStream<Void>.makeStream()
            let gate = DispatchSemaphore(value: .zero)
            defer { gate.signal() }
            let job = Task { @MainActor in
                defer { ready.continuation.finish() }
                return try await OmniAutomation.checkingBeforeDispatch({
                    ready.continuation.yield()
                    if gate.wait(timeout: .now() + Sample.timeout) == .timedOut {
                        Issue.record("等待排队撤销超时")
                    }
                }) {
                    try await SOPDispatch.submit(state, preview: view, model: model,
                                                 writer: host.writer(Sample.receipt), reader: host.reader())
                }
            }
            var events = ready.stream.makeAsyncIterator()
            let entered: Void? = await events.next()
            try #require(entered != nil)
            #expect(try host.journal.read().run?.pending != nil)
            job.cancel()
            gate.signal()
            await #expect(throws: TaskNotCreated.self) { try await job.value }
            let current = try host.journal.read()
            #expect(current.run == state.run && host.history.isEmpty)
            #expect(!model.omniRefresh.requiresRefresh && !model.omniWrites.busy)
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let confirmed = try await SOPDispatch.submit(current, preview: fresh, model: model,
                                                         writer: host.writer(Sample.receipt), reader: host.reader())
            #expect(confirmed.run?.confirmed == ["root"] && confirmed.run?.pending == nil)
            #expect(host.history == ["交付@-", "read@root"])
        }
    }

    @Test func restoredBackupWhileQueuedPreventsDispatchAndIsNotOverwritten() async throws {
        try await SOPFixture.run { model, entry in
            let (host, state, view) = try await begin(model, entry)
            let file = host.journal.home.appending(path: SOPJournal.Policy.file)
            let backup = try Data(contentsOf: file)
            let restored = OSAllocatedUnfairLock(initialState: false)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let writer = OmniTaskWriter { _ in
                calls.withLock { $0 += 1 }
                return Data(Sample.receipt.utf8)
            }
            // The outer check runs first on the same serial lane, after
            // reservation and before the writer's last dispatch check.
            await #expect(throws: (any Error).self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    let reserved = try host.journal.read()
                    #expect(reserved.run?.pending != nil)
                    try backup.write(to: file, options: .atomic)
                    restored.withLock { $0 = true }
                }) {
                    try await SOPDispatch.submit(state, preview: view, model: model,
                                                 writer: writer, reader: host.reader())
                }
            }
            #expect(restored.withLock { $0 })
            #expect(calls.withLock { $0 } == 0 && host.history.isEmpty)
            #expect(try host.journal.read() == state)
            #expect(try Data(contentsOf: file) == backup)
            #expect(!model.omniRefresh.requiresRefresh && !model.omniWrites.busy)
        }
    }

    @Test func cancellationThrownByTransportStillRequiresReconciliation() async throws {
        try await SOPFixture.run { model, entry in
            let (host, state, view) = try await begin(model, entry)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let writer = OmniTaskWriter { _ in
                calls.withLock { $0 += 1 }
                throw CancellationError()
            }
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(state, preview: view, model: model, writer: writer, reader: host.reader())
            }
            let current = try host.journal.read()
            #expect(current.run?.pending != nil && current.run?.pending?.receipt == nil)
            #expect(model.omniRefresh.requiresRefresh && !model.omniWrites.busy)
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(current, preview: view, model: model, writer: writer, reader: host.reader())
            }
            #expect(calls.withLock { $0 } == 1 && host.history.isEmpty)
        }
    }

    @Test func readbackPreflightFailurePreservesObservedReceipt() async throws {
        try await SOPFixture.run { model, entry in
            let (host, state, view) = try await begin(model, entry)
            await #expect(throws: (any Error).self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    if !host.history.isEmpty { throw CancellationError() }
                }) {
                    try await SOPDispatch.submit(state, preview: view, model: model,
                                                 writer: host.writer(Sample.receipt), reader: host.reader())
                }
            }
            #expect(try host.journal.read().run?.pending?.receipt == "root")
            #expect(host.history == ["交付@-"] && model.omniRefresh.requiresRefresh)
        }
    }
}
