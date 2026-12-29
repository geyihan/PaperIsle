import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("设置面板布局和旧偏好")
struct PreferencesLayoutTests {
    private typealias UI = PreferencesLayout
    private enum Sample {
        static let compact: CGFloat = 188, regular: CGFloat = 220
        static let minimum = CGSize(width: 760, height: 500), ideal = CGSize(width: 880, height: 640)
        static let version = "12.3.45", invalid = ["", " ", "0..1", ".3", "3.", "12\n4", "v1"]
        static let digit = "7", step = 1
    }

    @Test func sidebarWidthUsesFiniteWindowBounds() {
        #expect(UI.minimum == Sample.minimum)
        #expect(UI.ideal == Sample.ideal)
        let compact: [CGFloat] = [.nan, .infinity, -.infinity, -UI.minimum.width, .zero,
                                  UI.minimum.width, UI.compactWidth.nextDown]
        for width in compact { #expect(UI.sidebarWidth(for: width) == Sample.compact) }
        for width in [UI.compactWidth, UI.ideal.width, CGFloat.greatestFiniteMagnitude] {
            #expect(UI.sidebarWidth(for: width) == Sample.regular)
        }
    }

    @Test func sidebarFooterOnlyShowsBundledVersion() {
        let limit = UI.Sidebar.versionLimit
        let tooLong = String(repeating: Sample.digit, count: limit + Sample.step)
        #expect(UI.Sidebar.subtitle(Sample.version) == Sample.version)
        #expect(UI.Sidebar.subtitle(nil) == PreferencesPage.title)
        #expect(UI.Sidebar.subtitle(Sample.step) == PreferencesPage.title)
        for value in Sample.invalid + [tooLong] {
            #expect(UI.Sidebar.subtitle(value) == PreferencesPage.title)
        }
    }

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
