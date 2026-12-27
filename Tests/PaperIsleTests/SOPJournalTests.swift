import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("SOP 恢复记录只保留执行所需标识", .serialized)
@MainActor
struct SOPJournalTests {
    typealias Snapshot = SOPJournal.Snapshot

    private func withRun(_ operation: (Workspace, SOPPreview, SOPJournal, Snapshot) throws -> Void) async throws {
        try await SOPFixture.run { model, entry in
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let journal = SOPJournal(home: model.files.home)
            let initial = try journal.read()
            let selection = Set(preview.outline.nodes.map(\.id))
            let first = try journal.begin(initial, preview: preview, project: SOPFixture.project,
                                          selection: selection, model: model)
            #expect(throws: (any Error).self) {
                try journal.begin(initial, preview: preview, project: SOPFixture.project,
                                  selection: selection, model: model)
            }
            try operation(model, preview, journal, first)
            #expect(model.plans.items.isEmpty && !model.omniWrites.busy && model.taskLinks.items.isEmpty)
        }
    }

    @Test func restartAndLostResponseDoNotReplayOrForgetPendingStep() async throws {
        try await withRun { model, preview, journal, before in
            let sent = try journal.reserve(before, preview: preview, model: model)
            let resumed = try SOPJournal(home: journal.home).read()
            #expect(resumed.run == sent.run && resumed.run?.pending?.receipt == nil)
            #expect(throws: (any Error).self) { try journal.close(resumed) }
            #expect(throws: (any Error).self) { try journal.reserve(resumed, preview: preview, model: model) }
            #expect(throws: (any Error).self) { try journal.reserve(before, preview: preview, model: model) }
            #expect(throws: (any Error).self) { try journal.confirm("new", instance: UUID(), for: resumed) }
            for invalid in ["", "old.12", "a/b", "x?y", "x\n", String(repeating: "a", count: TaskLinkPolicy.maxID + 1)] {
                #expect(throws: (any Error).self) { try journal.record(invalid, for: resumed) }
            }
            let observed = try journal.record("new", for: resumed)
            #expect(throws: (any Error).self) { try journal.record("other", for: sent) }
            #expect(throws: (any Error).self) { try journal.confirm("other", instance: UUID(), for: observed) }
            #expect(throws: (any Error).self) { try journal.close(observed) }
            #expect(throws: (any Error).self) { try journal.rejected(observed, proof: TaskNotCreated("拒绝")) }
            let done = try journal.confirm("new", instance: UUID(), for: journal.read())
            #expect(done.run?.confirmed == ["new"] && done.run?.pending == nil)
            let second = try journal.reserve(done, preview: preview, model: model)
            #expect(throws: (any Error).self) { try journal.record("new", for: second) }
            let other = try journal.record("another", for: second)
            let instance = try #require(done.run?.instances.first)
            #expect(throws: (any Error).self) { try journal.confirm("another", instance: instance, for: other) }
            #expect(try journal.read().run == other.run)
        }
        try await withRun { model, preview, journal, initial in
            let second = try journal.reserve(initial, preview: preview, model: model)
            let returned = try journal.rejected(second, proof: TaskNotCreated("明确未创建"))
            #expect(returned.run?.next == initial.run?.next)
            #expect(try journal.close(returned).run == nil)
            #expect(try journal.read().run == nil)
        }
    }

    @Test func orderedProgressAndArchivePrivacy() async throws {
        try await withRun { model, preview, journal, initial in
            var state = initial
            let run = try #require(state.run)
            #expect(try run.nodes(in: preview) == preview.outline.nodes)
            for index in run.steps.indices {
                #expect(state.run?.next == run.steps[index])
                let sent = try journal.reserve(state, preview: preview, model: model)
                let receipt = "created_\(index)"
                let received = try journal.record(receipt, for: sent)
                state = try journal.confirm(receipt, instance: UUID(), for: received)
            }
            #expect(state.run?.complete == true && state.run?.next == nil)
            #expect(throws: (any Error).self) { try journal.reserve(state, preview: preview, model: model) }
            let file = journal.home.appending(path: SOPJournal.Policy.file)
            let text = try String(contentsOf: file, encoding: .utf8)
            for excluded in ["交付", "复核", "确认", "示例 SOP", "本机测试", journal.home.path, "body", "title"] {
                #expect(!text.contains(excluded))
            }
            #expect(try journal.read().run == state.run)
        }
    }

    @Test func malformedOrRedirectedRecordsNeverAuthorizeANewRun() async throws {
        try await withRun { model, preview, journal, initial in
            let file = journal.home.appending(path: SOPJournal.Policy.file)
            let pending = try journal.reserve(initial, preview: preview, model: model)
            let bytes = try Data(contentsOf: file)
            var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            var run = try #require(object["run"] as? [String: Any])
            run.removeValue(forKey: "pending")
            object["run"] = run
            let broken = try JSONSerialization.data(withJSONObject: object)
            for invalid in [broken, Data("{}".utf8), Data(repeating: 0, count: SOPJournal.Policy.maxBytes + 1)] {
                try invalid.write(to: file, options: .atomic)
                #expect(throws: (any Error).self) { try journal.read() }
                #expect(throws: (any Error).self) { try journal.record("unsafe", for: pending) }
                #expect(try Data(contentsOf: file) == invalid)
            }
            let saved = journal.home.appending(path: "safe")
            try bytes.write(to: saved)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: saved)
            #expect(throws: (any Error).self) { try journal.read() }
            #expect(throws: (any Error).self) { try journal.record("unsafe", for: pending) }
            #expect(try Data(contentsOf: saved) == bytes)
        }
    }

    @Test func movingToSameNamedProjectPathOrChangingCustomerInvalidatesResume() async throws {
        try await withRun { _, preview, _, initial in
            let run = try #require(initial.run)
            let directory = OmniCatalog(folders: [.init(id: "other", name: "同名目录", parentID: nil)],
                projects: [.init(id: run.project, name: "项目", folderID: "other", status: .active)],
                taskIDs: [], parents: [:], tags: [], plannedDates: [:], displayOnly: [])
            let projects = try SOPProjects(items: [], catalog: directory, work: PlanWorkScope(), customer: nil)
            let moved = SOPPreview(source: preview.source, outline: preview.outline, projects: projects,
                                   customer: nil, version: preview.version, permit: preview.permit)
            #expect(throws: (any Error).self) { try run.nodes(in: moved) }
            let movedRun = try SOPRun(preview: moved, project: run.project, selection: Set(run.steps.map(\.position)))
            let narrowed = SOPPreview(source: moved.source, outline: moved.outline, projects: projects,
                                      customer: .init(folderID: "other"), version: moved.version, permit: moved.permit)
            #expect(throws: (any Error).self) { try movedRun.nodes(in: narrowed) }
        }
    }

    @Test func stalePlanAndPermissionCannotReserve() async throws {
        try await withRun { model, preview, journal, initial in
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            #expect(throws: (any Error).self) { try journal.reserve(initial, preview: preview, model: model) }
            #expect(try journal.read().run == initial.run)
        }
        try await withRun { model, preview, journal, initial in
            let store = PlanStore(home: journal.home)
            try store.save(PlanItem(title: "另一个窗口"), replacing: nil)
            #expect(throws: (any Error).self) { try journal.reserve(initial, preview: preview, model: model) }
            #expect(try journal.read().run == initial.run)
        }
    }
}
