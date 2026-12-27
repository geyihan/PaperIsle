import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("SOP 长期映射与重导", .serialized)
@MainActor
struct SOPImportHistoryTests {
    private typealias Host = SOPDispatchTests.Host
    private typealias Snapshot = SOPJournal.Snapshot
    private static let receipts = ["root", "first", "nested", "second"]

    /// Use the same reservation, transport, read-back and local merge as the sheet.
    private func importTree(_ model: Workspace, _ entry: Entry, host: Host, count: Int) async throws -> Snapshot {
        let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
        let selection = Set(preview.outline.nodes.prefix(count).map(\.id))
        var state = try host.journal.begin(host.journal.read(), preview: preview, project: SOPFixture.project,
                                           selection: selection, model: model)
        for (index, id) in Self.receipts.prefix(count).enumerated() {
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            state = try await SOPDispatch.submit(state, preview: fresh, model: model,
                                                 writer: host.writer("{\"id\":\"\(id)\"}"),
                                                 reader: host.reader(index + 1))
            let reopened = try SOPJournal(home: model.files.home).read()
            #expect(reopened == state)
            #expect(reopened.run?.pending == nil && reopened.run?.confirmed.count == index + 1)
        }
        try #require(state.run?.complete == true)
        return state
    }

    private func assertNoReplay(_ model: Workspace, _ entry: Entry, host: Host, count: Int,
                                reason: Problem = SOPJournal.Policy.unchanged) async throws {
        let journal = SOPJournal(home: model.files.home)
        let closed = try journal.read()
        let history = host.history
        let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
        let selection = Set(preview.outline.nodes.prefix(count).map(\.id))
        do {
            _ = try journal.begin(closed, preview: preview, project: SOPFixture.project,
                                  selection: selection, model: model)
            Issue.record("重选已关联步骤不应生成新操作")
        } catch let failure as Problem {
            #expect(failure.message == reason.message)
        }
        await #expect(throws: (any Error).self) {
            try await SOPDispatch.submit(closed, preview: preview, model: model,
                                         writer: host.writer("{}"), reader: host.reader())
        }
        let final = try journal.read()
        #expect(final == closed && host.history == history)
    }

    @Test func partialCloseKeepsOnlyConfirmedNodesAndReusesTheOriginalParent() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let journal = host.journal
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let selection = Set(preview.outline.nodes.prefix(2).map(\.id))
            let initial = try journal.begin(journal.read(), preview: preview, project: SOPFixture.project,
                                            selection: selection, model: model)
            let first = try await SOPDispatch.submit(initial, preview: preview, model: model,
                                                     writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            let partial = try journal.close(first)
            let original = try #require(partial.binding(entry.id, SOPFixture.project))
            #expect(original.nodes.map(\.remote) == ["root"])
            let fresh = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let next = try journal.begin(journal.read(), preview: fresh, project: SOPFixture.project,
                                         selection: selection, model: model)
            #expect(next.run?.confirmed == ["root"] && next.run?.instances == first.run?.instances)
            let finished = try await SOPDispatch.submit(next, preview: fresh, model: model,
                                                        writer: host.writer(#"{"id":"first"}"#), reader: host.reader(2))
            let closed = try journal.close(finished)
            let binding = try #require(closed.binding(entry.id, SOPFixture.project))
            #expect(binding.id == original.id && binding.nodes.first == original.nodes.first)
            #expect(binding.nodes.map(\.remote) == ["root", "first"])
            #expect(binding.nodes.last?.parent == original.nodes.first?.id)
            #expect(host.history == ["交付@-", "read@root", "复核@root", "read@first"])
        }
    }

    @Test func closeAndRestartKeepDistinctSiblingsAndVerifiedAncestry() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let count = Self.receipts.count
            let complete = try await importTree(model, entry, host: host, count: count)
            let closed = try host.journal.close(complete)
            let restarted = try SOPJournal(home: model.files.home).read()
            #expect(restarted == closed && restarted.run == nil)
            try #require(restarted.bindings.count == 1)
            let binding = try #require(restarted.bindings.first)
            #expect(binding.key == entry.id && binding.project == SOPFixture.project && binding.folders.isEmpty)
            let nodes = binding.nodes.sorted { $0.position < $1.position }
            try #require(nodes.count == count)
            #expect(nodes.map(\.remote) == Self.receipts)
            #expect(Set(nodes.map(\.id)).count == count)
            #expect(nodes[0].parent == nil && nodes[1].parent == nodes[0].id)
            #expect(nodes[2].parent == nodes[1].id && nodes[3].parent == nodes[0].id)
            let outline = try SOPOutline(entry.doc.body)
            #expect(nodes.map(\.position) == outline.nodes.map(\.id))
            #expect(Set(nodes.map(\.edition)).count == 1)
            for (node, source) in zip(nodes, outline.nodes) {
                let task = try #require(model.plans.items.first { $0.remoteID == node.remote })
                #expect(node.instance == task.reviewIdentity)
                #expect(node.source == SOPBinding.digest(source.title))
                #expect(node.external == SOPBinding.digest(task.title))
                #expect(node.heading == (source.kind == .heading))
            }
            let file = model.files.home.appending(path: SOPJournal.Policy.file)
            let text = try String(contentsOf: file, encoding: .utf8)
            for secret in [model.files.home.path, entry.doc.title, "交付", "复核", "确认"] {
                #expect(!text.contains(secret))
            }
            #expect(throws: (any Error).self) { try host.journal.close(complete) }
            #expect(try host.journal.read() == closed)
            try await assertNoReplay(model, entry, host: host, count: count)
            #expect(host.history == ["交付@-", "read@root", "复核@root", "read@first",
                                     "确认@first", "read@nested", "复核@root", "read@second"])
        }
    }

    @Test func partialImportDoesNotIdentifyTheOnlySurvivingNamesake() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let state = try await importTree(model, entry, host: host, count: 2)
            _ = try host.journal.close(state)
            let saved = try SOPJournal(home: model.files.home).read()
            let binding = try #require(saved.binding(entry.id, SOPFixture.project))
            #expect(binding.nodes.last?.duplicate == true)
            let same = try SOPOutline(entry.doc.body)
            let original = try SOPMatching(binding: binding, nodes: same.inspectionNodes, edition: same.edition)
            #expect(original.matched[same.nodes[1].id]?.remote == "first")
            #expect(original.ambiguous.isEmpty && original.matched[same.nodes[3].id] == nil)

            let edited = try SOPOutline("# 交付\n- 复核\n  - 新增")
            let result = try SOPMatching(binding: binding, nodes: edited.inspectionNodes, edition: edited.edition)
            #expect(result.matched.count == 1 && result.removed.map(\.remote) == ["first"])
            #expect(result.ambiguous == Set(edited.nodes.dropFirst().map(\.id)))
            #expect(host.history == ["交付@-", "read@root", "复核@root", "read@first"])
        }
    }

    @Test func sameProjectNameDoesNotShareReceiptsAcrossIDs() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let count = 2
            let complete = try await importTree(model, entry, host: host, count: count)
            let closed = try host.journal.close(complete)
            let tasks = records(in: ActionFixture.facet)
            let catalog = ActionFixture.catalog(tasks.map { ActionFixture.item($0.id) }, parents: ["first": "root"])
            try model.plans.mergeSnapshot(.init(items: tasks, catalog: catalog), links: [])
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let other = try #require(preview.projects.options.first { $0.id != SOPFixture.project })
            #expect(other.name == ActionFixture.facet.name)
            let next = try host.journal.begin(closed, preview: preview, project: other.id,
                                              selection: Set(preview.outline.nodes.prefix(count).map(\.id)), model: model)
            let run = try #require(next.run)
            #expect(run.project == other.id && run.confirmed.isEmpty && run.instances.isEmpty && !run.complete)
            #expect(next.bindings.contains { $0.project == SOPFixture.project && $0.key == entry.id })
            #expect(host.history == ["交付@-", "read@root", "复核@root", "read@first"])
        }
    }

    private func records(in project: PlanFacet) -> [OmniPlanRecord] {
        zip(Self.receipts, ["交付", "复核"]).map { id, title in
            OmniPlanRecord(id: id, title: title, project: project, tags: [],
                           planned: nil, due: nil, completed: nil, status: .open)
        }
    }

    @Test(arguments: [false, true])
    func missingTasksAndMovedDirectoryCannotRecreateBoundSteps(moved: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let count = 2
            let complete = try await importTree(model, entry, host: host, count: count)
            _ = try host.journal.close(complete)
            let folder = OmniCatalog.Folder(id: "other", name: "其他目录", parentID: nil)
            let project = OmniCatalog.Project(id: SOPFixture.project, name: ActionFixture.facet.name,
                                              folderID: moved ? folder.id : nil, status: .active)
            let tasks = moved ? records(in: PlanFacet(id: project.id, path: [folder.name, project.name])) : []
            let catalog = OmniCatalog(folders: moved ? [folder] : [], projects: [project], taskIDs: tasks.map(\.id),
                                      parents: moved ? ["first": "root"] : [:], tags: [], plannedDates: [:], displayOnly: [])
            try model.plans.mergeSnapshot(.init(items: tasks, catalog: catalog), links: [])
            try await assertNoReplay(model, entry, host: host, count: count,
                                     reason: moved ? SOPJournal.Policy.stale : SOPJournal.Policy.unchanged)
        }
    }

    @Test func legacyReceiptStaysLockedAndUnknownSchemasArePreserved() async throws {
        try await SOPFixture.run { model, entry in
            let host = Host(model.files.home)
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let run = try SOPRun(preview: preview, project: SOPFixture.project,
                                 selection: Set(preview.outline.nodes.map(\.id)))
            // Use the original field list so future members cannot leak into the legacy fixture.
            let object: [String: Any] = [
                "id": run.id.uuidString, "key": try JSONSerialization.jsonObject(with: JSONEncoder().encode(run.key)),
                "digest": run.digest.base64EncodedString(), "project": run.project,
                "steps": try JSONSerialization.jsonObject(with: JSONEncoder().encode(run.steps)),
                "confirmed": [], "instances": [],
                "pending": ["token": UUID().uuidString, "reservedAt": Date.now.timeIntervalSinceReferenceDate,
                            "version": preview.version.uuidString, "receipt": "root"] as [String: Any]
            ]
            var archive: [String: Any] = ["schema": 1, "revision": UUID().uuidString,
                                           "phase": "received", "run": object]
            let path = model.files.home.appending(path: SOPJournal.Policy.file)
            let legacy = try JSONSerialization.data(withJSONObject: archive)
            try legacy.write(to: path, options: .atomic)
            let state = try host.journal.read()
            #expect(state.run?.pending?.receipt == "root" && state.bindings.isEmpty)
            #expect(throws: (any Error).self) { try host.journal.close(state) }
            await #expect(throws: (any Error).self) {
                try await SOPDispatch.submit(state, preview: preview, model: model,
                                             writer: host.writer("{}"), reader: host.reader())
            }
            #expect(host.history.isEmpty)
            #expect(try Data(contentsOf: path) == legacy)
            archive["schema"] = SOPJournal.Policy.schema + 1
            let future = try JSONSerialization.data(withJSONObject: archive)
            try future.write(to: path, options: .atomic)
            #expect(throws: (any Error).self) { try host.journal.read() }
            #expect(try Data(contentsOf: path) == future)
        }
    }
}
