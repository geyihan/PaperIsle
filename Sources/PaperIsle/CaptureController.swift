import AppKit
import SwiftUI
import IsleCore
import OSLog

/// Only the application owns these opt-in, process-wide integrations. Opening
/// another workspace or a test fixture must never register a second hotkey.
@MainActor
final class CaptureController: NSObject, ObservableObject, NSPopoverDelegate {
    enum Option: String {
        case menu = "PaperIsle.quickCapture.menuBar"
        case shortcut = "PaperIsle.quickCapture.globalShortcut"
        case summary = "PaperIsle.quickCapture.showSummary"
    }

    enum Copy {
        static let action = "快速捕获…", status = "在菜单栏显示纸屿"
        static let shortcut = "全局快速捕获 " + GlobalCaptureShortcut.label
        static let icon = "square.and.pencil"
        static let exitTitle = "快速捕获中仍有未保存的内容"
        static let exitMessage = "关闭捕获窗口会暂存输入，退出纸屿会丢失这些内容。"
        static let resume = "继续编辑", discard = "放弃并退出"
        static let writing = "快速捕获正在保存，请稍后退出。"
    }

    private let defaults: UserDefaults
    private let shortcut: GlobalCaptureShortcut
    private let panel = GlobalCapturePanel()
    let draft = QuickCaptureDraft()
    private weak var workspace: Workspace?
    private var reopen: (() -> Void)?
    private var status: NSStatusItem?
    private var popover: NSPopover?

    @Published var menuEnabled: Bool {
        didSet {
            guard oldValue != menuEnabled else { return }
            defaults.set(menuEnabled, forKey: Option.menu.rawValue)
            updateMenu()
        }
    }
    @Published var showSummary: Bool {
        didSet { defaults.set(showSummary, forKey: Option.summary.rawValue) }
    }
    @Published var shortcutEnabled: Bool {
        didSet {
            guard oldValue != shortcutEnabled else { return }
            defaults.set(shortcutEnabled, forKey: Option.shortcut.rawValue)
            updateShortcut()
        }
    }
    @Published private(set) var shortcutIssue: String?
    var staysRunning: Bool { status != nil || shortcut.isRegistered }

    override convenience init() {
        self.init(defaults: .standard, shortcut: GlobalCaptureShortcut())
    }

    init(defaults: UserDefaults, shortcut: GlobalCaptureShortcut) {
        self.defaults = defaults
        self.shortcut = shortcut
        menuEnabled = defaults.bool(forKey: Option.menu.rawValue)
        showSummary = defaults.bool(forKey: Option.summary.rawValue)
        shortcutEnabled = defaults.bool(forKey: Option.shortcut.rawValue)
        super.init()
    }

    func connect(_ model: Workspace, reopen: @escaping () -> Void) {
        workspace = model
        self.reopen = reopen
        updateMenu()
        updateShortcut()
    }

    func shutdown() {
        shortcut.stop()
        removeMenu()
        panel.dismiss()
        workspace = nil
        reopen = nil
    }

    private func updateShortcut() {
        guard let workspace, shortcutEnabled else {
            shortcut.stop()
            shortcutIssue = nil
            return
        }
        let active = shortcut.start { [weak self] in self?.showCapture() }
        shortcutIssue = shortcut.issue
        if !active, let shortcutIssue {
            Desktop.log.warning("Global capture shortcut unavailable")
            workspace.notify(shortcutIssue)
        }
    }

    private func removeMenu() {
        popover?.close()
        popover = nil
        if let status { NSStatusBar.system.removeStatusItem(status) }
        status = nil
    }

    private func updateMenu() {
        guard menuEnabled, workspace != nil else { removeMenu(); return }
        guard status == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            Desktop.log.error("Cannot create capture menu")
            return
        }
        button.image = NSImage(systemSymbolName: Copy.icon, accessibilityDescription: Policy.displayName)
        button.toolTip = Policy.displayName
        button.target = self
        button.action = #selector(toggleMenu)
        status = item
    }

    @objc private func toggleMenu() {
        guard let button = status?.button, let model = workspace else { return }
        if let popover, popover.isShown { popover.performClose(nil); return }
        let menu = NSPopover()
        menu.behavior = .transient
        menu.delegate = self
        let host = NSHostingController(rootView: CaptureMenuView(model: model, controller: self))
        host.sizingOptions = []
        menu.contentViewController = host
        menu.contentSize = CaptureMenuView.panelSize
        popover = menu
        menu.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        popover = nil
        closed.contentViewController = nil
    }

    func showMain() {
        popover?.close()
        NSApp.activate(ignoringOtherApps: true)
        reopen?()
    }

    func quit() {
        popover?.close()
        NSApp.terminate(nil)
    }

    func showCapture() {
        guard let model = workspace else { return }
        popover?.close()
        panel.present(title: QuickCaptureForm.title, size: QuickCaptureForm.panelSize,
                      onCancel: { [weak self] in
                          self?.draft.hide { [weak self] in self?.panel.dismiss() }
                      }) {
            QuickCaptureForm(model: model, draft: draft, close: { [weak self] in self?.panel.dismiss() })
        }
    }

    func allowsTermination() -> Bool {
        if draft.busy {
            workspace?.notify(Copy.writing)
            NSSound.beep()
            return false
        }
        guard draft.hasInput else { return true }
        let prompt = NSAlert()
        prompt.messageText = Copy.exitTitle
        prompt.informativeText = Copy.exitMessage
        prompt.addButton(withTitle: Copy.resume)
        prompt.addButton(withTitle: Copy.discard)
        guard prompt.runModal() == .alertSecondButtonReturn else {
            showCapture()
            return false
        }
        return true
    }
}
