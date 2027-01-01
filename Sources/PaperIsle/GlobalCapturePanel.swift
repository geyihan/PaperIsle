import AppKit
import Carbon.HIToolbox
import IsleCore
import OSLog
import SwiftUI

/// A nonactivating panel temporarily borrows keyboard focus from the active
/// application. Ordering it out returns focus without activating another app
/// on behalf of a user who may already have switched windows.
@MainActor
final class GlobalCapturePanel: NSObject, NSWindowDelegate {
    private(set) var window: NSPanel?
    private var cancel: (@MainActor () -> Void)?
    var isVisible: Bool { window?.isVisible == true }

    func present<Content: View>(title: String, size: CGSize, onCancel: @escaping @MainActor () -> Void,
                                @ViewBuilder content: () -> Content) {
        guard let panel = windowForPresentation(title: title, size: size, onCancel: onCancel, content: content)
        else { return }
        if let sheet = panel.attachedSheet {
            sheet.makeKeyAndOrderFront(nil)
            return
        }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main,
           !panel.isVisible || panel.screen !== screen || !screen.visibleFrame.intersects(panel.frame) {
            let bounds = screen.visibleFrame
            var frame = NSRect(origin: .zero, size: panel.frame.size)
            frame.origin = NSPoint(x: bounds.midX - frame.midX, y: bounds.midY - frame.midY)
            panel.setFrame(panel.constrainFrameRect(frame, to: screen), display: false)
        }
        panel.makeKeyAndOrderFront(nil)
        Desktop.log.debug("Quick capture panel presented")
    }

    /// Reusing the host preserves the draft, input method and undo manager
    /// when a second invocation arrives during text entry or a pending save.
    func windowForPresentation<Content: View>(title: String, size: CGSize,
                                              onCancel: @escaping @MainActor () -> Void,
                                              @ViewBuilder content: () -> Content) -> NSPanel? {
        if let window { return window }
        guard !title.clean.isEmpty, title.count <= Policy.maxName,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              size.width.isFinite, size.height.isFinite, size.width > .zero, size.height > .zero,
              size.width <= Desktop.launchSize.width, size.height <= Desktop.launchSize.height else {
            Desktop.log.error("Invalid quick capture panel configuration")
            return nil
        }
        let panel = CaptureWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled, .closable, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        panel.title = title
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isExcludedFromWindowsMenu = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let host = NSHostingController(rootView: content())
        host.sizingOptions = []
        panel.contentViewController = host
        panel.setContentSize(size)
        cancel = onCancel
        panel.delegate = self
        window = panel
        return panel
    }

    /// Only the editor can decide when the draft is safe to release.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return false }
        if let sheet = sender.attachedSheet { sheet.makeKeyAndOrderFront(nil) }
        else { cancel?() }
        return false
    }

    func dismiss() {
        guard let panel = window else { return }
        cancel = nil
        window = nil
        panel.delegate = nil
        panel.orderOut(nil)
        panel.close()
        panel.contentViewController = nil
        Desktop.log.debug("Quick capture panel dismissed")
    }
}

@MainActor
private final class CaptureWindow: NSPanel {
    private enum Key {
        static let escape = UInt16(kVK_Escape)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    private var composing: Bool { (firstResponder as? NSTextInputClient)?.hasMarkedText() == true }

    override func performClose(_ sender: Any?) {
        _ = (delegate as? GlobalCapturePanel)?.windowShouldClose(self)
    }

    override func cancelOperation(_ sender: Any?) {
        if !composing { performClose(sender) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection(TabPolicy.keys) == .command,
           event.charactersIgnoringModifiers?.lowercased() == TabPolicy.closeKey {
            if !event.isARepeat { performClose(nil) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == Key.escape,
           event.modifierFlags.intersection(TabPolicy.keys).isEmpty, !composing {
            if !event.isARepeat { performClose(nil) }
            return
        }
        super.sendEvent(event)
    }
}
