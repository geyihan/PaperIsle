import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("主窗口内的设置面板")
struct PreferencesPresentationTests {
    private typealias Layout = PreferencesPresentation
    private typealias UI = PreferencesLayout
    private enum Sample {
        static let query = "授权"
        static let twoSides: CGFloat = 2
    }

    @Test func sizeAndSidebarRespectAvailableSpace() {
        #expect(Layout.panelSize(in: Desktop.launchSize) == UI.ideal)
        let panel = Layout.panelSize(in: Desktop.minSize)
        let margin = Layout.clearance * Sample.twoSides
        #expect(panel.width + margin <= Desktop.minSize.width)
        #expect(panel.height + margin <= Desktop.minSize.height)
        let listHeight = panel.height - UI.inset * Sample.twoSides - UI.gap * Sample.twoSides
            - UI.Sidebar.searchHeight - UI.Sidebar.appIcon
        let height = UI.Sidebar.height(in: listHeight)
        let count = CGFloat(PreferencesPage.allCases.count)
        #expect((height + UI.Sidebar.rowSpacing) * count - UI.Sidebar.rowSpacing <= listHeight)
        #expect(UI.Sidebar.height(in: UI.ideal.height) == UI.Sidebar.rowHeight)
        for invalid: CGFloat in [.nan, .infinity, -.infinity, .zero, -UI.minimum.height] {
            #expect(Layout.panelSize(in: CGSize(width: invalid, height: invalid)) == UI.minimum)
            #expect(UI.Sidebar.height(in: invalid) == UI.Sidebar.compactRowHeight)
        }
    }

    @Test func mountedWindowFollowsOwnerAndEscapeClearsBeforeClosing() throws {
        try withOwner { model, owner in
            let controller = model.preferencesWindow
            let child = try attach(model, to: owner)
            controller.attachToOwner(child)
            #expect(owner.childWindows?.filter { $0 === child }.count == 1)
            #expect(child.canBecomeKey && !child.isOpaque && !child.hasShadow)
            #expect(child.frame == owner.frame)
            owner.setContentSize(Desktop.minSize)
            NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: owner)
            #expect(child.frame == owner.frame)
            let page = controller.navigation.page
            controller.navigation.search(Sample.query)
            child.cancelOperation(nil)
            #expect(controller.navigation.query.isEmpty && controller.navigation.page == page)
            #expect(controller.window === child)
            child.cancelOperation(nil)
            #expect(controller.window == nil && child.parent == nil)
            let reopened = try attach(model, to: owner)
            #expect(reopened !== child)
            reopened.performClose(nil)
            #expect(controller.window == nil && reopened.parent == nil)
        }
    }

    @Test func mainPanelAndOwnerClosureRemoveOverlay() throws {
        try withOwner { model, owner in
            let controller = model.preferencesWindow
            let child = try attach(model, to: owner)
            NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: owner)
            #expect(controller.window == nil && child.parent == nil)
            let reopened = try attach(model, to: owner)
            owner.close()
            #expect(controller.window == nil && reopened.parent == nil)
        }
    }

    @Test func pendingMenuRequestCanBeCancelledBeforeMount() {
        withOwner { model, owner in
            let controller = model.preferencesWindow
            var requested = false
            controller.presentAfterReopening(model) { requested = true }
            #expect(requested && controller.window == nil)
            controller.close()
            controller.register(owner)
            #expect(controller.window == nil)
        }
    }

    private func withOwner(_ run: (Workspace, NSWindow) throws -> Void) rethrows {
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let model = Workspace(files: WorkspaceFiles(home: home))
        let owner = NSWindow(contentRect: CGRect(origin: .zero, size: Desktop.launchSize),
                             styleMask: .borderless, backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        owner.alphaValue = .zero
        defer {
            model.preferencesWindow.unregister(owner)
            owner.close()
            try? FileManager.default.removeItem(at: home)
        }
        try run(model, owner)
    }

    private func attach(_ model: Workspace, to owner: NSWindow) throws -> PreferencesChildWindow {
        let controller = model.preferencesWindow
        controller.register(owner)
        let child = try #require(controller.windowForPresentation(model) as? PreferencesChildWindow)
        child.alphaValue = .zero
        controller.attachToOwner(child)
        #expect(child.parent === owner)
        return child
    }
}
