import SwiftUI
import OSLog

/// One window per workspace. Reuse the live navigation state, never replace a
/// pending confirmation or retain the workspace through a closed hosting view.
@MainActor
final class PreferencesWindow: NSObject, NSWindowDelegate {
    let navigation = PreferencesNavigation(defaults: .standard)
    let timer: OmniActionInstaller
    let companion: OmniActionInstaller
    private(set) var window: NSWindow?
    private weak var owner: NSWindow?
    private weak var reopening: Workspace?
    private var closeAfterSheet = false

    override convenience init() {
        self.init(timer: OmniActionInstaller(kind: .timer), companion: OmniActionInstaller(kind: .companion))
    }

    init(timer: OmniActionInstaller, companion: OmniActionInstaller) {
        self.timer = timer
        self.companion = companion
        super.init()
    }

    func register(_ host: NSWindow) {
        guard owner !== host else { return }
        if let owner { unregister(owner) }
        owner = host
        if let workspace = reopening {
            reopening = nil
            present(workspace, page: nil)
        }
    }

    func unregister(_ host: NSWindow) {
        guard owner === host else { return }
        owner = nil
        close()
    }

    /// ⌘, can reopen the app before the SwiftUI window is mounted.
    func presentAfterReopening(_ workspace: Workspace, reopen: () -> Void) {
        guard workspace.canShowPreferences else { return }
        if let owner, owner.isMiniaturized {
            owner.deminiaturize(nil)
            present(workspace, page: nil)
        } else if owner != nil {
            reopen()
            present(workspace, page: nil)
        } else {
            reopening = workspace
            reopen()
        }
    }

    @discardableResult private func focusSheet(of window: NSWindow?) -> Bool {
        guard var sheet = window?.attachedSheet else { return false }
        while let next = sheet.attachedSheet { sheet = next }
        sheet.makeKeyAndOrderFront(nil)
        return true
    }

    func present(_ workspace: Workspace, page: PreferencesPage?) {
        guard workspace.canShowPreferences, !focusSheet(of: window), !focusSheet(of: owner) else { return }
        navigation.open(page)
        let target = windowForPresentation(workspace)
        attachToOwner(target)
        if target.isMiniaturized { target.deminiaturize(nil) }
        target.makeKeyAndOrderFront(nil)
    }

    func attachToOwner(_ target: NSWindow) {
        guard let owner, target === window, target is PreferencesChildWindow, target.parent == nil else { return }
        if owner.isMiniaturized { owner.deminiaturize(nil) }
        target.setFrame(owner.frame, display: false)
        owner.addChildWindow(target, ordered: .above)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(resizeWithOwner), name: NSWindow.didResizeNotification, object: owner)
        center.addObserver(self, selector: #selector(ownerClosing), name: NSWindow.willCloseNotification, object: owner)
        center.addObserver(self, selector: #selector(ownerPresenting), name: NSWindow.willBeginSheetNotification, object: owner)
        Desktop.log.debug("Preferences attached to workspace")
    }

    @objc private func resizeWithOwner(_ notification: Notification) {
        guard let owner, notification.object as? NSWindow === owner, let window, window.parent === owner,
              window.frame != owner.frame else { return }
        window.setFrame(owner.frame, display: true)
    }

    @objc private func ownerClosing(_ notification: Notification) {
        guard let owner, notification.object as? NSWindow === owner else { return }
        unregister(owner)
    }

    @objc private func ownerPresenting(_ notification: Notification) {
        guard notification.object as? NSWindow === owner else { return }
        mainPanelOpened()
    }

    func windowForPresentation(_ workspace: Workspace) -> NSWindow {
        if let window { return window }
        let created: NSWindow
        if let owner {
            let view = PreferencesOverlay(workspace: workspace, navigation: navigation)
            let host = NSHostingController(rootView: view)
            host.sizingOptions = []
            let child = PreferencesChildWindow(contentRect: owner.frame, styleMask: [.borderless, .closable],
                                               backing: .buffered, defer: false)
            child.isOpaque = false
            child.backgroundColor = .clear
            child.hasShadow = false
            child.isExcludedFromWindowsMenu = true
            child.collectionBehavior = [.fullScreenAuxiliary]
            child.contentViewController = host
            created = child
        } else {
            // Isolated hosts without a mounted workspace keep a native window.
            let host = NSHostingController(rootView: Preferences(workspace: workspace, navigation: navigation))
            created = NSWindow(contentViewController: host)
            created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            created.setContentSize(PreferencesLayout.ideal)
            created.center()
        }
        created.title = PreferencesPage.title
        created.isReleasedWhenClosed = false
        created.isRestorable = false
        created.delegate = self
        created.contentMinSize = PreferencesLayout.minimum
        window = created
        return created
    }

    func requestClose() {
        guard !focusSheet(of: window) else { return }
        close()
    }

    func close() {
        reopening = nil
        window?.close()
    }

    func mainPanelOpened() {
        // A second window can open a panel while a plan draft or permission
        // confirmation is still attached here. Preserve that sheet and its input.
        if window?.attachedSheet != nil { closeAfterSheet = true }
        else { close() }
    }

    func windowDidEndSheet(_ notification: Notification) {
        guard closeAfterSheet, let window, notification.object as? NSWindow === window else { return }
        // AppKit finishes detaching the sheet after issuing the notification.
        Task { @MainActor [weak self, weak window] in
            guard let self, let window, window === self.window, self.closeAfterSheet,
                  window.attachedSheet == nil else { return }
            self.close()
        }
    }

    func cancelPluginRequests() {
        timer.cancelPending()
        companion.cancelPending()
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        closeAfterSheet = false
        if let window, let parent = window.parent {
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didResizeNotification, object: parent)
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: parent)
            center.removeObserver(self, name: NSWindow.willBeginSheetNotification, object: parent)
            parent.removeChildWindow(window)
        }
        cancelPluginRequests()
        navigation.search("")
        window = nil
        Desktop.log.debug("Preferences closed")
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
