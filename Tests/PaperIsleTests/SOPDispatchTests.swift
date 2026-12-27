import Foundation
import IsleCore
import IsleStorage
import os
import Testing
@testable import PaperIsle

@Suite("SOP 独立确认与逐条回读", .serialized)
@MainActor
struct SOPDispatchTests {
    struct Host: Sendable {
        let journal: SOPJournal
        private let calls = OSAllocatedUnfairLock(initialState: [String]())
        init(_ home: URL) { journal = SOPJournal(home: home) }
        var history: [String] { calls.withLock { $0 } }

        func writer(_ reply: String, revoke: OmniAutomation.Permit? = nil) -> OmniTaskWriter {
            OmniTaskWriter { data in
                let change = try JSONDecoder().decode(OmniTaskChange.self, from: data)
                let pending = try #require(journal.read().run?.pending)
                #expect(pending.receipt == nil)
                #expect(change.note == nil && change.id == nil && change.after.projectID == "work")
                #expect(change.sop?.project == "work" && change.sop?.name == "项目")
                #expect(change.sop?.ancestors.first?.id == change.after.parentID)
                #expect(!String(decoding: data, as: UTF8.self).contains("示例 SOP"))
                calls.withLock { $0.append(change.after.title + "@" + (change.after.parentID ?? "-")) }
                revoke?.invalidate()
                return Data(reply.utf8)
            }
        }

        func reader(_ count: Int = 1, renamed: Bool = false, wrongParent: Bool = false) -> OmniPlanReader {
            OmniPlanReader {
                let id = try #require(journal.read().run?.pending?.receipt)
                calls.withLock { $0.append("read@" + id) }
                typealias Row = [String: Any]
                let project: Row = ["id": "work", "name": "项目", "folderID": NSNull(), "status": "active"]
                let path: Row = ["id": "work", "path": ["项目"]]
                func task(_ id: String, title: String, parent: String? = nil) -> Row {
                    var row: Row = ["id": id, "title": title, "project": path, "tags": [], "status": "open",
                                    "planned": NSNull(), "due": NSNull(), "completed": NSNull(), "parentID": NSNull(),
                                    "displayOnly": false]
                    if let parent { row["parentID"] = parent }
                    return row
                }
                let rows = Array([task("root", title: renamed ? "其他" : "交付"),
                                  task("first", title: "复核", parent: wrongParent ? nil : "root"),
                                  task("nested", title: "确认", parent: "first"),
                                  task("second", title: "复核", parent: "root")].prefix(count))
                let response: Row = ["folderCount": 0, "folders": [], "projectCount": 1, "projects": [project],
                                     "tagCount": 0, "tags": [], "count": rows.count, "items": rows]
                return try JSONSerialization.data(withJSONObject: response)
            }
        }
    }

    private func begin(_ model: Workspace, _ entry: Entry) async throws -> (Host, SOPJournal.Snapshot, SOPPreview) {
        let host = Host(model.files.home)
        let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
        let state = try host.journal.begin(host.journal.read(), preview: preview, project: SOPFixture.project,
                                           selection: Set(preview.outline.nodes.map(\.id)), model: model)
        return (host, state, preview)
    }

    @Test func eachCallCreatesOneNodeWithVerifiedParentAndRejectsReplay() async throws {
        try await SOPFixture.run { model, entry in
            let (host, initial, _) = try await begin(model, entry)
            var current = initial
            for (index, id) in ["root", "first", "nested", "second"].enumerated() {
                let view = try await SOPPreview.prepare(entry, in: model, customer: nil)
                current = try await SOPDispatch.submit(current, preview: view, model: model,
                                                      writer: host.writer("{\"id\":\"\(id)\"}"), reader: host.reader(index + 1))
                #expect(current.run?.confirmed.count == index + 1 && current.run?.pending == nil)
                #expect(try host.journal.read().run == current.run)
                #expect(current.run?.instances.last == model.plans.items.first(where: { $0.remoteID == id })?.reviewIdentity)
                #expect(!model.omniWrites.busy && !model.omniRefresh.requiresRefresh)
            }
            #expect(current.run?.complete == true)
            let view = try await SOPPreview.prepare(entry, in: model, customer: nil)
            for stale in [initial, current] {
                await #expect(throws: (any Error).self) {
                    try await SOPDispatch.submit(stale, preview: view, model: model,
                                                 writer: host.writer("{}"), reader: host.reader())
                }
            }
            #expect(host.history == ["交付@-", "read@root", "复核@root", "read@first",
                                     "确认@first", "read@nested", "复核@root", "read@second"])
            #expect(model.taskLinks.items.isEmpty)
        }
    }

    @Test func concurrentConfirmationAndDuplicateReceiptNeverReplay() async throws {
        try await SOPFixture.run { model, entry in
            let (host, initial, preview) = try await begin(model, entry)
            let attempts = (0..<2).map { _ in
                Task { @MainActor in
                    try? await SOPDispatch.submit(initial, preview: preview, model: model,
                                                  writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
                }
            }
            var results = [SOPJournal.Snapshot]()
            for attempt in attempts {
                if let state = await attempt.value { results.append(state) }
            }
            try #require(results.count == 1)
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(results[0], preview: fresh, model: model,
                                             writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            }
            let after = try #require(host.journal.read().run)
            #expect(after.pending != nil && after.pending?.receipt == nil && after.confirmed == ["root"])
            #expect(host.history == ["交付@-", "read@root", "复核@root"])
            #expect(model.omniRefresh.requiresRefresh)
        }
    }

    @Test func cancellationDuringTransportPreservesReceiptWithoutReadingOrResending() async throws {
        try await SOPFixture.run { model, entry in
            let (host, initial, preview) = try await begin(model, entry)
            let cancel = OSAllocatedUnfairLock(initialState: Optional<@Sendable () -> Void>.none)
            let writer = OmniTaskWriter { _ in
                cancel.withLock { $0 }?()
                return Data(#"{"id":"root"}"#.utf8)
            }
            let job = Task { @MainActor in
                try await SOPDispatch.submit(initial, preview: preview, model: model,
                                             writer: writer, reader: host.reader())
            }
            cancel.withLock { $0 = { job.cancel() } }
            defer { cancel.withLock { $0 = nil } }
            await #expect(throws: (any Error).self) { try await job.value }
            let run = try #require(host.journal.read().run)
            #expect(job.isCancelled && run.pending?.receipt == "root" && run.confirmed.isEmpty)
            #expect(model.omniRefresh.requiresRefresh && host.history.isEmpty && !model.omniWrites.busy)
        }
    }

    @Test func localAncestorRenameStopsBeforeReservation() async throws {
        try await SOPFixture.run { model, entry in
            let (host, initial, preview) = try await begin(model, entry)
            let current = try await SOPDispatch.submit(initial, preview: preview, model: model,
                                                       writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            let changed = OmniPlanRecord(id: "root", title: "更换上级", project: ActionFixture.facet, tags: [],
                                         planned: nil, due: nil, completed: nil, status: .open)
            try model.plans.mergeSnapshot(.init(items: [changed], catalog: ActionFixture.catalog([ActionFixture.item("root")])),
                                          links: [])
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(current, preview: fresh, model: model,
                                             writer: host.writer("{}"), reader: host.reader())
            }
            #expect(try host.journal.read().run == current.run)
            #expect(host.history == ["交付@-", "read@root"] && !model.omniRefresh.requiresRefresh)
        }
    }

    @Test func onlyDefinitiveFailurePermitsNewConfirmation() async throws {
        try await SOPFixture.run { model, entry in
            let (host, initial, preview) = try await begin(model, entry)
            await #expect(throws: TaskNotCreated.self) {
                try await SOPDispatch.submit(initial, preview: preview, model: model,
                                             writer: host.writer(#"{"failure":"project"}"#), reader: host.reader())
            }
            let next = try host.journal.read()
            #expect(next.run == initial.run && !model.omniRefresh.requiresRefresh)
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(next, preview: preview, model: model,
                                             writer: host.writer("timeout"), reader: host.reader())
            }
            let uncertain = try host.journal.read()
            #expect(uncertain.run?.pending != nil && uncertain.run?.pending?.receipt == nil)
            #expect(model.omniRefresh.requiresRefresh)
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(uncertain, preview: preview, model: model,
                                             writer: host.writer("{}"), reader: host.reader())
            }
            #expect(host.history == ["交付@-", "交付@-"])
        }
    }

    @Test(arguments: [true, false]) func lateReceiptSurvivesRevocationOrReadMismatch(revoke: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let (host, initial, preview) = try await begin(model, entry)
            let writer = host.writer(#"{"id":"root"}"#, revoke: revoke ? preview.permit : nil)
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(initial, preview: preview, model: model,
                                             writer: writer, reader: host.reader(renamed: true))
            }
            let run = try #require(host.journal.read().run)
            #expect(run.pending?.receipt == "root" && run.confirmed.isEmpty)
            #expect(model.plans.items.isEmpty && model.plans.generation == preview.version)
            #expect(host.history == (revoke ? ["交付@-"] : ["交付@-", "read@root"]))
            #expect(model.omniRefresh.requiresRefresh)
        }
    }

    @Test(arguments: [true, false]) func rejectChangedAncestorOrMovedChild(changedAncestor: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let (host, initial, preview) = try await begin(model, entry)
            let current = try await SOPDispatch.submit(initial, preview: preview, model: model,
                                                       writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(current, preview: fresh, model: model, writer: host.writer(#"{"id":"first"}"#),
                                             reader: host.reader(2, renamed: changedAncestor, wrongParent: !changedAncestor))
            }
            let run = try #require(host.journal.read().run)
            #expect(run.pending?.receipt == "first" && run.confirmed == ["root"])
            #expect(model.plans.items.map(\.title) == ["交付"] && model.plans.generation == fresh.version)
            #expect(host.history == ["交付@-", "read@root", "复核@root", "read@first"])
        }
    }

    @Test(arguments: [true, false]) func preflightRejectsSourceOrAccessChange(revoke: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let (host, initial, preview) = try await begin(model, entry)
            if revoke {
                try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            } else {
                var document = entry.doc
                document.body += "\n- 新增"
                _ = try LibraryStore.save(document, in: entry.library)
            }
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(initial, preview: preview, model: model,
                                             writer: host.writer("{}"), reader: host.reader())
            }
            #expect(host.history.isEmpty && !model.omniWrites.busy)
            #expect(try host.journal.read().run == initial.run)
        }
    }
}
