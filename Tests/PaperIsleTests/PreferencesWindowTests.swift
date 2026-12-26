import Foundation
import Testing
@testable import PaperIsle

@MainActor
struct PreferencesWindowTests {
    @Test func reopenPreservesPageAndExplicitTargetWins() {
        let nav = PreferencesNavigation()
        nav.open(.omniFocus)
        nav.open(nil)
        #expect(nav.page == .omniFocus)
        nav.open(.general)
        #expect(nav.page == .general)
    }

    @Test func searchIsBoundedAndDoesNotChangeSelectionUntilSubmit() {
        let nav = PreferencesNavigation()
        nav.search("  omnifocus   同步 ")
        #expect(nav.matches == [.omniFocus])
        #expect(nav.page == .general)
        nav.submit()
        #expect(nav.page == .omniFocus && nav.query.isEmpty)
        nav.search(String(repeating: "x", count: PreferencesLayout.searchLimit + 1))
        #expect(nav.query.count == PreferencesLayout.searchLimit)
        nav.submit()
        #expect(nav.page == .omniFocus && nav.matches.isEmpty)
        nav.open(nil)
        #expect(nav.matches == PreferencesPage.allCases)
    }

    @Test func rememberOnlyKnownIdentifiers() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("future", forKey: PreferencesLayout.key)
        let nav = PreferencesNavigation(defaults: defaults)
        #expect(nav.page == .general)
        nav.open(.omniFocus)
        nav.search("private")
        let restored = PreferencesNavigation(defaults: defaults)
        #expect(restored.page == .omniFocus && restored.query.isEmpty)
    }

    @Test func managementRoutingAndPrivateSearch() {
        #expect(PreferencesPage.matching("MCP") == [.mcp])
        #expect(PreferencesPage.matching("挂载") == [.libraries])
        #expect(PreferencesPage.matching("深色") == [.appearance])
        #expect(PreferencesPage.matching("字号") == [.reading])
        #expect(PreferencesPage.matching("备份") == [.backup])
        let nav = PreferencesNavigation()
        nav.open(.reading)
        nav.search("恢复")
        nav.open(.libraries)
        #expect(nav.page == .libraries && nav.query.isEmpty)
    }

    @Test func busyWorkspaceRejectsConflictingNavigation() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let model = Workspace(files: WorkspaceFiles(home: home))
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(model.canShowPreferences)
        model.panel = .quickOpen
        model.showPreferences(.omniFocus)
        #expect(model.panel?.id == Panel.quickOpen.id)
        #expect(model.preferencesWindow.window == nil)
        model.panel = nil
        model.inProgress = true
        #expect(!model.canShowPreferences)
        model.inProgress = false
        model.editingPlan = true
        #expect(!model.canShowPreferences)
        #expect(!FileManager.default.fileExists(atPath: model.files.settings.path))
    }
}
