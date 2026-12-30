import Foundation
import Testing
@testable import PaperIsle

@MainActor
struct PlannerPreferencesTests {
    @Test func offlineScopeAndStaleEdits() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        #expect(PreferencesPage.matching("工作时段") == [.planner])
        #expect(!model.omniEnabled)
        let snapshot = try await PlannerSettingsRoute.capacity.prepare(model)
        let tags = try await PlannerSettingsRoute.tags.prepare(model)
        let quadrants = try await PlannerSettingsRoute.quadrants.prepare(model)
        guard case .capacity = snapshot.editor, case .tags = tags.editor,
              case .quadrants(let input, _, _) = quadrants.editor else {
            Issue.record("计划设置入口不对应"); return
        }
        #expect(!input.request.omniEnabled && !input.request.calendarEnabled)
        try snapshot.check(model)
        #expect(!model.omniWrites.busy && model.panel == nil)
        var prefs = model.plans.preferences
        prefs.hideEmpty.toggle()
        try model.plans.configure(prefs)
        for stale in [snapshot, tags, quadrants] {
            #expect(throws: (any Error).self) { try stale.check(model) }
        }
        #expect(model.plans.preferences == prefs)
    }

    @Test func offlineDirectoryAndMissingScopeNeverExposeCachedRemoteTags() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let store = model.plans
        let local = try PlanFacet.local("本地")
        let remote = PlanFacet(id: "external", path: ["外部"])
        try store.save(PlanItem(title: "本地任务", tags: [local]), replacing: nil)
        try store.merge([OmniPlanRecord(id: "task", title: "缓存项目", project: nil, tags: [remote],
                                        planned: nil, due: nil, completed: nil, status: .open)], links: [], at: .now)
        let original = store.generation
        let tags = try await PlannerSettingsRoute.tags.prepare(model)
        let quad = try await PlannerSettingsRoute.quadrants.prepare(model)
        guard case .tags(let tree) = tags.editor, case .quadrants(_, let directory, _) = quad.editor else {
            Issue.record("目录类型不符"); return
        }
        #expect(tree.tags == [local])
        #expect(directory.byID[local.id] != nil && directory.byID[remote.id] == nil)
        #expect(store.generation == original)
        var prefs = store.preferences
        prefs.workScope = .init(includedFolders: ["missing"])
        try store.configure(prefs)
        for route in [PlannerSettingsRoute.tags, .quadrants] {
            await #expect(throws: (any Error).self) { try await route.prepare(model) }
        }
        #expect(store.preferences == prefs)
        _ = try await PlannerSettingsRoute.capacity.prepare(model)
    }

    @Test func refusesWhenBusy() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        model.panel = .quickOpen
        await #expect(throws: (any Error).self) { try await PlannerSettingsRoute.tags.prepare(model) }
        #expect(model.panel?.id == Panel.quickOpen.id)
    }
}
