import SwiftUI
import AppKit

/// Limit tab commands to this window. An attached panel keeps its own shortcuts.
/// Delegate messages other than the close decision still go to SwiftUI.
struct EditorWindowBridge: NSViewRepresentable {
    let model: Workspace

    func makeNSView(context: Context) -> Host { Host(model: model) }
    func updateNSView(_ view: Host, context: Context) {}
    static func dismantleNSView(_ view: Host, coordinator: ()) { view.uninstall() }

    private nonisolated final class WindowDelegate: NSObject, NSWindowDelegate {
        private weak var host: Host?
        private(set) weak var original: NSWindowDelegate?

        init(host: Host, original: NSWindowDelegate?) {
            self.host = host
            self.original = original
            super.init()
        }

        override func responds(to selector: Selector!) -> Bool {
            if super.responds(to: selector) { return true }
            guard Thread.isMainThread, let original else { return false }
            return original.responds(to: selector)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            guard Thread.isMainThread, let original, original.responds(to: selector) else {
                return super.forwardingTarget(for: selector)
            }
            return original
        }

        @MainActor func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard let host else { return original?.windowShouldClose?(sender) ?? true }
            return host.windowShouldClose(sender)
        }
    }

    @MainActor final class Host: NSView {
        private weak var model: Workspace?
        private weak var owner: NSWindow?
        private var delegateProxy: WindowDelegate?
        private var original: NSWindowDelegate? { delegateProxy?.original }
        private var monitor: Any?

        init(model: Workspace) {
            self.model = model
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard owner !== window else { return }
            uninstall()
            guard let window else { return }
            owner = window
            model?.planner.hostWindow = window
            let proxy = WindowDelegate(host: self, original: window.delegate)
            delegateProxy = proxy
            window.delegate = proxy
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown]) { [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let owner, let delegateProxy, owner.delegate === delegateProxy {
                owner.delegate = delegateProxy.original
            }
            if let owner, model?.planner.hostWindow === owner { model?.planner.hostWindow = nil }
            owner = nil
            delegateProxy = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let model, let owner, event.window === owner, owner.attachedSheet == nil,
                  model.panel == nil, !model.plannerHomeLocked, model.closingEditor == nil else { return false }
            if event.type == .otherMouseDown {
                guard event.buttonNumber == TabPolicy.middleButton, owner.isKeyWindow,
                      let id = model.editors.tabHits.tab(at: event.locationInWindow, in: owner),
                      let session = model.editorTabs.first(where: { $0.id == id }) else { return false }
                if model.canSwitchEditor { model.closeEditor(session) }
                return true
            }
            if model.referenceFocus.command(event, in: owner, model: model) { return true }
            let flags = event.modifierFlags.intersection(TabPolicy.keys)
            if event.keyCode == TabPolicy.tabCode && (flags == .control || flags == TabPolicy.cycleKeys) {
                model.cycleEditor(flags.contains(.shift) ? TabPolicy.previous : TabPolicy.next)
                return true
            }
            let key = event.charactersIgnoringModifiers?.lowercased()
            if model.activeEditor?.isReadOnly == true {
                if flags == [.command, .shift], key == ReadOnlyTabPolicy.captureKey {
                    if !event.isARepeat && model.canSwitchEditor { model.captureSelection.send(()) }
                    return true
                }
                let action: ReadingAction?
                if flags == .command, key == String(MarkdownLayout.find.character) {
                    action = .find
                } else if flags == [.command, .option], key == String(TabPolicy.outlineKey.character) {
                    action = .outline
                } else if key == ReadOnlyTabPolicy.matchKey, flags == .command || flags == [.command, .shift] {
                    action = flags.contains(.shift) ? .previous : .next
                } else {
                    action = nil
                }
                if let action {
                    if !event.isARepeat && model.canSwitchEditor { model.readingActions.send(action) }
                    return true
                }
            } else if let session = model.activeEditor {
                // Find and focus share the same letter. Route by the exact
                // modifier set before SwiftUI resolves key equivalents.
                if flags == .command, key == String(MarkdownLayout.find.character),
                   let markdown = session.markdown, markdown.view?.isEditable == true, !markdown.finding {
                    if !event.isARepeat && model.canSwitchEditor { markdown.startSearch() }
                    return true
                }
                if flags == [.command, .shift], key == String(TabPolicy.focusKey.character) {
                    if !event.isARepeat && model.canSwitchEditor { session.commands.send(.focus) }
                    return true
                }
                if flags == [.command, .option], key == String(TabPolicy.outlineKey.character) {
                    if !event.isARepeat && model.canSwitchEditor { session.commands.send(.outline) }
                    return true
                }
            }
            guard flags == .command else { return false }
            switch key {
            case TabPolicy.newKey:
                if !event.isARepeat { model.newDocument() }
            case TabPolicy.closeKey where model.activeEditorID != nil:
                if !event.isARepeat { model.closeEditor() }
            case TabPolicy.saveKey:
                guard let session = model.activeEditor else { return false }
                if !event.isARepeat && !model.inProgress && model.editors.batchTarget == nil &&
                    session.markdown?.view?.inlineTable.finish() != false && session.ready && model.canSwitchEditor {
                    Task { await session.finish(.save) }
                } else { NSSound.beep() }
            default: return false
            }
            return true
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if let model, model.showingPlannerHome {
                guard sender.attachedSheet == nil, !model.plannerHomeLocked, model.canSwitchEditor else {
                    if model.planner.homeDraft { model.notify(PlannerHomeUI.pending) }
                    return false
                }
            }
            guard let model, !model.editorTabs.isEmpty else { return original?.windowShouldClose?(sender) ?? true }
            guard model.panel == nil, sender.attachedSheet == nil, model.prepareEditorClose(),
                  original?.windowShouldClose?(sender) != false else { return false }
            guard model.editorTabs.contains(where: \.needsDecision) else {
                model.rememberEditorTabs()
                for tab in model.editorTabs { model.releaseEditor(tab) }
                return true
            }
            guard model.confirmEditorExit() else { return false }
            Task { [weak sender] in
                guard await model.stageEditorTabs(), let sender else { return }
                for tab in model.editorTabs { model.releaseEditor(tab) }
                sender.close()
            }
            return false
        }
    }
}
