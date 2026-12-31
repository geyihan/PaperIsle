import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@MainActor @Suite(.serialized)
struct CompanionNoteTests {
    typealias Preview = OmniCompanionRequest.Preview
    private enum Limits {
        static let startupTimeout: Duration = .seconds(30)
    }

    private func fixture(_ home: URL, project: Bool = false) async throws -> (Workspace, OmniCompanionRequest, OmniCompanionRequest.Selection) {
        let files = WorkspaceFiles(home: home)
        var state = LocalState(examples: false)
        var prefs = ExtensionPreferences()
        prefs.set(.omniFocus, enabled: true)
        state.extensions = prefs
        try state.save(to: files.settings)
        let tasks = [ActionFixture.item("workItem")]
        let records = tasks.map { OmniPlanRecord(id: $0.title, title: $0.title, project: $0.project, tags: [],
                                                  planned: nil, due: nil, completed: nil, status: .open) }
        try PlanStore(home: home).mergeSnapshot(.init(items: records, catalog: ActionFixture.catalog(tasks)), links: [])
        let model = Workspace(files: files)
        let route = try #require(project ? OmniCompanionRoute(projectID: ActionFixture.facet.id) : OmniCompanionRoute(taskID: "workItem"))
        model.openURL(try #require(URL(string: route.address)))
        let deadline = ContinuousClock.now + Limits.startupTimeout
        while model.inProgress || model.panel == nil || model.busySearching || model.indexStatus == .working {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = OmniCompanionRequest(route: route, version: model.plans.generation)
        let selection = try await request.localSelection(store: model.plans, enabled: model.companionEnabled)
        return (model,request,selection)
    }

    @Test(arguments: [false,true]) func separateCommitAndLink(project: Bool) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let (model,request,selection) = try await fixture(home, project: project)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        let target: CompanionNote.Target
        if project { target = .project(try #require(selection.project)) }
        else { target = .task(try #require(selection.rows.first)) }
        let draft = try CompanionNote(model: model, request: request, permit: model.omniRefresh.permit, target: target)
        let name = draft.title
        draft.title = ""
        await #expect(throws: (any Error).self) { try await draft.save(model) }
        #expect(!draft.committed)
        draft.title = name
        try await draft.save(model)
        let saved = try #require(draft.saved)
        let key = EntryKey(library: draft.destination, document: saved.id)
        #expect(!draft.linked && model.materialEntry(key)?.doc == saved)
        await #expect(throws: (any Error).self) { try await draft.save(model) }
        let destination = draft.destination
        draft.destination = UUID()
        await #expect(throws: (any Error).self) { try await draft.link(model) }
        draft.destination = destination
        try await draft.link(model)
        #expect(draft.linked)
        await #expect(throws: (any Error).self) { try await draft.link(model) }
        let reloaded = PlanStore(home: home)
        if project { #expect(reloaded.projectDocuments[ActionFixture.facet.id] == [key]) }
        else { #expect(reloaded.items.first?.materials?.map(\.key) == [key]) }
        #expect(model.writable.first?.library.documents.count == 1)
    }

    @Test func revocationBlocksSavingAndFocus() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let (model,request,selection) = try await fixture(home)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        let row = try #require(selection.rows.first)
        let permit = model.omniRefresh.permit
        let note = try CompanionNote(model: model, request: request, permit: permit, target: .task(row))
        try LocalState(examples: false).save(to: model.files.settings)
        await #expect(throws: (any Error).self) { try await note.save(model) }
        #expect(throws: (any Error).self) { try request.enterFocus(row, model: model, permit: permit) }
        #expect(model.focusSession == nil && !note.committed)
    }

    @Test func revocationDuringEncodingLeavesOnlyTheSavedNote() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let (model, request, selection) = try await fixture(home)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        let row = try #require(selection.rows.first)
        let permit = model.omniRefresh.permit
        let draft = try CompanionNote(model: model, request: request, permit: permit, target: .task(row))
        try await draft.save(model)
        let doc = try #require(draft.saved)
        let key = EntryKey(library: draft.destination, document: doc.id)
        let stamp = MaterialReviewStamp(model, customer: nil), files = model.files
        let task = try request.checkedItem(row, in: model, permit: permit)
        var checked = false
        do {
            try await model.plans.linkCompanionNote(key, to: .task(task), version: request.version) {
                try LocalState(examples: false).save(to: files.settings)
            } verifyAccess: {
                checked = true
                try stamp.checkAccess(files)
            }
            Issue.record("授权已失效")
        } catch { #expect(checked) }
        await #expect(throws: (any Error).self) { try await draft.link(model) }
        #expect(model.plans.generation == request.version && !draft.linked)
        #expect(PlanStore(home: home).items.first?.materials == nil)
        #expect(model.materialEntry(key)?.doc == doc)
    }

    @Test func focusStartsPausedAndRefreshRejectsRollover() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let (model,request,selection) = try await fixture(home)
        defer { model.omniRefresh.stop(); model.markdownMonitor.synchronize([]) }
        let row = try #require(selection.rows.first)
        let other = Preview(task: row.task, occurrence: UUID(), title: row.title, project: row.project,
                            status: row.status, planned: nil, due: nil, projectID: row.projectID)
        var moved = row
        moved.projectID = "different"
        #expect(!request.matchesRefresh(selection, .init(project: nil, rows: [moved], paths: selection.paths)))
        #expect(request.matchesRefresh(selection, selection))
        #expect(!request.matchesRefresh(selection, .init(project: nil, rows: [row], paths: [["newParent"], []])))
        #expect(!request.matchesRefresh(selection, .init(project: nil, rows: [other], paths: selection.paths)))
        try request.enterFocus(row, model: model, permit: model.omniRefresh.permit)
        #expect(model.focusSession?.running == false)
        #expect(model.focusSession?.elapsedSeconds == 0)
        model.endFocusSession(reopenPlanner: false)
    }

    @Test func manualHandoffBeatsAnAutomaticProbe() async throws {
        var count = 0, success = false
        let sync = OmniRefreshController { trigger in
            #expect(trigger == .manual)
            count += 1
            return .init(tasks: 1, projects: 1, folders: 0)
        }
        defer { sync.stop() }
        var prefs = ExtensionPreferences()
        prefs.set(.omniFocus, enabled: true)
        try prefs.setRefresh(.five)
        sync.configure(prefs, foreground: true, blocked: true)
        sync.refreshCompanion(release: { sync.configure(prefs, foreground: true, blocked: false) },
                              success: { success = true }, failure: { Issue.record("刷新不应失败") })
        let deadline = ContinuousClock.now + .seconds(5)
        while sync.reading != nil {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
        #expect(success && count == 1 && !sync.companionRefreshing)
    }
}
