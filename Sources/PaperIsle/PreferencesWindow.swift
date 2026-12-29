import SwiftUI

/// One window per workspace. Reuse the live navigation state, never replace a
/// pending confirmation or retain the workspace through a closed hosting view.
@MainActor
final class PreferencesWindow: NSObject, NSWindowDelegate {
    let navigation = PreferencesNavigation(defaults: .standard)
    let timer: OmniActionInstaller
    let companion: OmniActionInstaller
    private(set) var window: NSWindow?

    override convenience init() {
        self.init(timer: OmniActionInstaller(kind: .timer), companion: OmniActionInstaller(kind: .companion))
    }

    init(timer: OmniActionInstaller, companion: OmniActionInstaller) {
        self.timer = timer
        self.companion = companion
        super.init()
    }

    func present(_ workspace: Workspace, page: PreferencesPage?) {
        guard workspace.canShowPreferences else { return }
        if let sheet = window?.attachedSheet {
            sheet.makeKeyAndOrderFront(nil)
            return
        }
        navigation.open(page)
        let target = windowForPresentation(workspace)
        if target.isMiniaturized { target.deminiaturize(nil) }
        target.makeKeyAndOrderFront(nil)
    }

    func windowForPresentation(_ workspace: Workspace) -> NSWindow {
        if let window { return window }
        let host = NSHostingController(rootView: Preferences(workspace: workspace, navigation: navigation))
        let created = NSWindow(contentViewController: host)
        created.title = PreferencesPage.title
        created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        created.isReleasedWhenClosed = false
        created.isRestorable = false
        created.delegate = self
        created.setContentSize(PreferencesLayout.ideal)
        created.contentMinSize = PreferencesLayout.minimum
        created.center()
        window = created
        return created
    }

    func close() { window?.close() }

    func mainPanelOpened() {
        // A second window can open a panel while a plan draft or permission
        // confirmation is still attached here. Preserve that sheet and its input.
        if window?.attachedSheet == nil { close() }
    }

    func cancelPluginRequests() {
        timer.cancelPending()
        companion.cancelPending()
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        cancelPluginRequests()
        navigation.search("")
        window = nil
    }
}

extension Workspace {
    var canShowPreferences: Bool {
        panel == nil && !inProgress && !editingPlan && !plannerHomeLocked && !omniWrites.busy
    }

    func showPreferences(_ page: PreferencesPage? = nil) {
        preferencesWindow.present(self, page: page)
    }
}
