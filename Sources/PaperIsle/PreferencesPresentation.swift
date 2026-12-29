import AppKit
import SwiftUI

enum PreferencesPresentation {
    static let clearance: CGFloat = 24
    static let radius: CGFloat = 20, windowRadius: CGFloat = 12
    static let shadowRadius: CGFloat = 28, shadowOffset: CGFloat = 12
    static let dim = 0.27, shadow = 0.18

    /// The application's minimum window is larger than the minimum panel.
    /// AppKit can briefly supply zero or invalid sizes while changing spaces.
    static func panelSize(in available: CGSize) -> CGSize {
        func extent(_ value: CGFloat, minimum: CGFloat, ideal: CGFloat) -> CGFloat {
            guard value.isFinite, value > .zero else { return minimum }
            return min(ideal, max(minimum, value - clearance - clearance))
        }
        let minSize = PreferencesLayout.minimum, ideal = PreferencesLayout.ideal
        return CGSize(width: extent(available.width, minimum: minSize.width, ideal: ideal.width),
                      height: extent(available.height, minimum: minSize.height, ideal: ideal.height))
    }
}

/// One transparent child covers only the owning workspace. The panel remains
/// the key window for text input, alerts, and all nested settings sheets.
struct PreferencesOverlay: View {
    private typealias Layout = PreferencesPresentation
    let workspace: Workspace
    let navigation: PreferencesNavigation

    var body: some View {
        GeometryReader { proxy in
            let size = Layout.panelSize(in: proxy.size)
            ZStack {
                // The calendar can have an unsaved inline selection. Outside
                // clicks stay in this window without dismissing the draft.
                RoundedRectangle(cornerRadius: Layout.windowRadius, style: .continuous)
                    .fill(.black.opacity(Layout.dim))
                    .contentShape(Rectangle())
                    .accessibilityHidden(true)
                Preferences(workspace: workspace, navigation: navigation)
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: Layout.radius, style: .continuous))
                    .contentShape(Rectangle())
                    .shadow(color: .black.opacity(Layout.shadow), radius: Layout.shadowRadius, y: Layout.shadowOffset)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
    }
}

@MainActor final class PreferencesChildWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override func performClose(_ sender: Any?) {
        (delegate as? PreferencesWindow)?.requestClose()
    }

    override func cancelOperation(_ sender: Any?) {
        guard let controller = delegate as? PreferencesWindow else { return }
        controller.navigation.cancel(close: controller.requestClose)
    }
}

/// Capture the actual SwiftUI window even when no editor is installed. Never
/// claim the editor delegate or attach to another workspace's key window.
struct PreferencesAnchor: NSViewRepresentable {
    let controller: PreferencesWindow

    func makeNSView(context: Context) -> Anchor { Anchor(controller) }
    func updateNSView(_ view: Anchor, context: Context) {}

    @MainActor final class Anchor: NSView {
        private weak var controller: PreferencesWindow?
        private weak var owner: NSWindow?

        init(_ controller: PreferencesWindow) {
            self.controller = controller
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard owner !== window else { return }
            if let owner { controller?.unregister(owner) }
            owner = window
            if let window { controller?.register(window) }
        }
    }
}
