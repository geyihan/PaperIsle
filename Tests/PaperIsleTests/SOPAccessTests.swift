import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@Suite("SOP 跨进程授权与挂载复核", .serialized)
@MainActor
struct SOPAccessTests {
    private typealias Host = SOPDispatchTests.Host
    private enum Sample {
        static let timeout: Duration = .seconds(12)
        static let poll: Duration = .milliseconds(10)
        static let receipt = #"{"id":"root"}"#
        static let shared = "共享来源"
        static let reply = #"""
        {"folderCount":0,"folders":[],"projectCount":1,
         "projects":[{"id":"work","name":"项目","folderID":null,"status":"active"}],
         "tagCount":0,"tags":[],"count":1,
         "items":[{"id":"root","title":"交付","project":{"id":"work","path":["项目"]},
         "tags":[],"status":"open","planned":null,"due":null,"completed":null,
         "parentID":null,"displayOnly":false}]}
        """#
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + Sample.timeout
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: Sample.poll)
        }
    }

    private func begin(_ model: Workspace, _ entry: Entry) async throws
        -> (Host, SOPJournal.Snapshot, SOPPreview) {
        let host = Host(model.files.home)
        let view = try await SOPPreview.prepare(entry, in: model, customer: nil)
        let state = try host.journal.begin(host.journal.read(), preview: view, project: SOPFixture.project,
                                           selection: Set(view.outline.nodes.map(\.id)), model: model)
        return (host, state, view)
    }

    @Test func staleWindowCannotPreviewOrReopenAfterExternalRevocation() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let view = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let sheet = SOPSession(model: model, customer: nil, writer: host.writer(Sample.receipt),
                                   reader: host.reader(), preview: view)
            sheet.open()
            defer { sheet.cancel() }
            var settings = try LocalState.read(from: model.files.settings)
            settings.serif.toggle()
            try settings.save(to: model.files.settings)
            try await view.recheck(model)
            #expect(sheet.review != nil && !sheet.accessLost)
            settings.extensions = nil
            try settings.save(to: model.files.settings)
            try await waitFor { sheet.accessLost }
            #expect(model.companionEnabled && sheet.review == nil && sheet.problem == SOPSession.Message.revoked)
            await #expect(throws: (any Error).self) { try await SOPPreview.prepare(entry, in: model, customer: nil) }
            let blocked = SOPSession(model: model, customer: nil, writer: host.writer(Sample.receipt),
                                     reader: host.reader(), preview: view)
            blocked.open()
            #expect(blocked.review == nil && blocked.snapshot == nil && blocked.start(.choose(entry)) == nil)
            #expect(host.history.isEmpty)
        }
    }

    @Test func removedReadOnlyMountStopsPreviewEvenWhenOriginalFileStillExists() async throws {
        try await SOPFixture.run { model, _ in
            let root = model.files.home.appending(path: Sample.shared, directoryHint: .isDirectory)
            let library = try LibraryStore.create(at: root, name: Sample.shared, hierarchical: true)
            let document = Document(title: Sample.shared, body: SOPFixture.body)
            let shared = try LibraryStore.save(document, in: library)
            var settings = try LocalState.read(from: model.files.settings)
            try settings.register(Shelf(library: shared, mode: .readOnly))
            try settings.save(to: model.files.settings)
            model.refresh()
            try await waitFor { !model.inProgress && !model.busySearching && model.indexStatus != .working }
            let entry = try #require(model.materialEntry(.init(library: shared.id, document: document.id)))
            let view = try await SOPPreview.prepare(entry, in: model, customer: nil)
            settings.mounts.removeAll()
            settings.baselines = nil
            try settings.save(to: model.files.settings)
            #expect(throws: (any Error).self) { try view.check(model) }
            await #expect(throws: (any Error).self) { try await SOPPreview.prepare(entry, in: model, customer: nil) }
            #expect(try LibraryStore.load(at: root).revision == shared.revision)
        }
    }

    @Test func revokeOnQueueRollsBackOnlyUnsentReservation() async throws {
        try await SOPFixture.run { model, entry in
            let (host, state, view) = try await begin(model, entry)
            let settings = model.files.settings
            await #expect(throws: TaskNotCreated.self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    try LocalState(examples: false).save(to: settings)
                }) {
                    try await SOPDispatch.submit(state, preview: view, model: model,
                                                 writer: host.writer(Sample.receipt), reader: host.reader())
                }
            }
            #expect(host.history.isEmpty && !model.omniRefresh.requiresRefresh)
            #expect(try host.journal.read().run == state.run)
        }
    }

    @Test func editOnQueueCannotSendOldTitle() async throws {
        try await SOPFixture.run { model, entry in
            let (host, state, view) = try await begin(model, entry)
            await #expect(throws: TaskNotCreated.self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    var changed = entry.doc
                    changed.body += "\n- 追加"
                    _ = try LibraryStore.save(changed, in: entry.library)
                }) {
                    try await SOPDispatch.submit(state, preview: view, model: model,
                                                 writer: host.writer(Sample.receipt), reader: host.reader())
                }
            }
            #expect(host.history.isEmpty && !model.omniRefresh.requiresRefresh)
            #expect(try host.journal.read().run == state.run)
            #expect(try LibraryStore.load(at: entry.library.root).revision != entry.library.revision)
        }
    }

    @Test func revokeAfterSendRetainsReceiptAndDoesNotMerge() async throws {
        for duringRead in [false, true] {
            try await SOPFixture.run { model, entry in
                let (host, state, view) = try await begin(model, entry)
                let settings = model.files.settings
                let writer = OmniTaskWriter { _ in
                    if !duringRead { try LocalState(examples: false).save(to: settings) }
                    return Data(Sample.receipt.utf8)
                }
                let reader = OmniPlanReader {
                    #expect(duringRead)
                    try LocalState(examples: false).save(to: settings)
                    return Data(Sample.reply.utf8)
                }
                await #expect(throws: (any Error).self) {
                    try await SOPDispatch.submit(state, preview: view, model: model, writer: writer, reader: reader)
                }
                let run = try #require(host.journal.read().run)
                #expect(run.pending?.receipt == "root" && run.confirmed.isEmpty)
                #expect(model.omniRefresh.requiresRefresh && model.plans.generation == view.version)
                #expect(model.plans.items.isEmpty)
            }
        }
    }
}
