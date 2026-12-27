import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("独立设置窗口布局和旧偏好")
struct PreferencesLayoutTests {
    @Test func pageCatalogAndSearch() {
        let pages = PreferencesPage.allCases
        #expect(Set(pages.map(\.id)).count == pages.count)
        for page in pages {
            #expect(NSImage(systemSymbolName: page.info.icon, accessibilityDescription: nil) != nil)
            #expect(PreferencesPage.matching(page.info.title).contains(page))
            for label in page.labels {
                #expect(PreferencesPage.matching(label).contains(page))
            }
        }
        #expect(PreferencesPage.matching("正文字号") == [.reading])
        #expect(PreferencesPage.matching("后台自动同步") == [.omniFocus])
        #expect(PreferencesPage.matching("每日容量与工作时段") == [.planner])
        #expect(PreferencesPage.matching("扩展 OmniFocus") == [.omniFocus])
        #expect(PreferencesPage.matching("授权") == [.mcp])
        #expect(PreferencesPage.matching("四象限") == [.planner])
        #expect(PreferencesPage.matching("任务清单").isEmpty)
    }

    @Test func reusesWindowAndReleasesOnClose() throws {
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let controller = model.preferencesWindow
        defer { controller.close() }
        let initial = controller.windowForPresentation(model)
        #expect(initial === controller.windowForPresentation(model))
        #expect(initial.contentMinSize == PreferencesLayout.minimum)
        #expect(!initial.isRestorable && !initial.isVisible)
        controller.mainPanelOpened()
        #expect(controller.window == nil)
        let next = controller.windowForPresentation(model)
        #expect(next !== initial)
        controller.close()
        #expect(controller.window == nil && model.panel == nil)
    }

    @Test func allPanesInBothAppearancesDoNotMutateWorkspace() async throws {
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let files = WorkspaceFiles(home: home)
        for style in PaperStyle.allCases {
            var appearance = MistAppearance()
            appearance.style = style
            try LocalState(appearance: appearance).save(to: files.settings)
            let before = try Data(contentsOf: files.settings)
            let model = Workspace(files: files)
            for page in PreferencesPage.allCases {
                for mode in [ColorScheme.light, .dark] {
                    // Give launch, search and refresh jobs a turn on the same main actor.
                    await Task.yield()
                    autoreleasepool { checkPane(model, page: page, mode: mode) }
                }
            }
            #expect(!model.omniEnabled && model.preferencesWindow.timer.state == .ready)
            #expect(model.preferencesWindow.companion.state == .ready)
            #expect(try Data(contentsOf: files.settings) == before)
        }
    }

    private func checkPane(_ model: Workspace, page: PreferencesPage, mode: ColorScheme) {
        let nav = PreferencesNavigation()
        nav.open(page)
        let view = Preferences(workspace: model, navigation: nav).environment(\.colorScheme, mode)
        let host = NSHostingView(rootView: view)
        for size in [PreferencesLayout.minimum, PreferencesLayout.ideal] {
            host.setFrameSize(size)
            host.layoutSubtreeIfNeeded()
            #expect(host.bounds.size == size)
            #expect(host.fittingSize.width > .zero && host.fittingSize.width <= PreferencesLayout.ideal.width)
            #expect(host.fittingSize.height > .zero && host.fittingSize.height <= PreferencesLayout.ideal.height)
        }
        #expect(nav.page == page && model.panel == nil)
    }
}
