import SwiftUI
import AppKit

/// The window routes middle clicks using the actual clipped tab strip. The
/// marker does not intercept selection, closing, dragging or context menus.
struct EditorTabHit: NSViewRepresentable {
    let id: UUID
    let registry: Registry

    final class Marker: NSView {
        var id: UUID?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor final class Registry {
        private let markers = NSHashTable<Marker>.weakObjects()
        func register(_ view: Marker) { markers.add(view) }
        func tab(at point: NSPoint, in window: NSWindow) -> UUID? {
            markers.allObjects.first {
                $0.window === window && !$0.isHiddenOrHasHiddenAncestor &&
                    // Unclipped SwiftUI hosting views can report the entire scroll viewport.
                    $0.bounds.intersection($0.visibleRect).contains($0.convert(point, from: nil))
            }?.id
        }
    }

    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        registry.register(view)
        return view
    }

    func updateNSView(_ view: Marker, context: Context) { view.id = id }
}
