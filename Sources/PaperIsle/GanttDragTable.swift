import AppKit
import SwiftUI

/// A press belongs to the original listing, never to a reused hosting view.
/// Keep transient state out of the store and avoid rebuilding other rows.
struct GanttDragSession {
    let listingID: UUID
    let index: Int
    let task: PlanItem
    let plot: CGRect
    let press: CGPoint
    private(set) var dragging = false

    mutating func update(to point: CGPoint, period: GanttPeriod) -> GanttDragTarget? {
        if abs(point.x - press.x) >= GanttDragUI.threshold || abs(point.y - press.y) >= GanttDragUI.threshold {
            dragging = true
        }
        guard dragging, plot.contains(point), let planned = task.planned else { return nil }
        return period.dragTarget(x: point.x - plot.minX, width: plot.width, planned: planned, deadline: task.due)
    }

    func matches(_ listing: GanttListing) -> Bool {
        guard listing.id == listingID, listing.lines.indices.contains(index),
              case .task(let row, _) = listing.lines[index] else { return false }
        return row.canMove && row.id == task.id
    }
}

@MainActor final class GanttDragTable: NSTableView {
    private struct Hit {
        let task: PlanItem
        let plot: CGRect
        let handle: GanttDragHandle
    }

    private var parent: GanttTable? { (dataSource as? GanttTable.Coordinator)?.parent }
    private var session: GanttDragSession?
    private var preview: NSHostingView<GanttDragPreview>?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var tracking = false

    private func plot(at index: Int) -> CGRect {
        let cell = frameOfCell(atColumn: .zero, row: index)
        let inset = GanttUI.labelWidth(cell.width)
        return CGRect(x: cell.minX + inset, y: cell.minY, width: max(.zero, cell.width - inset), height: cell.height)
    }

    private func handle(at index: Int, parent: GanttTable) -> Hit? {
        let listing = parent.listing
        guard parent.enabled, parent.move != nil, listing.period.zoom != .month,
              listing.lines.indices.contains(index), case .task(let row, _) = listing.lines[index],
              row.canMove, let day = row.item.planned else { return nil }
        let frame = plot(at: index)
        guard let block = GanttBlock(period: listing.period, size: frame.size, planned: day, deadline: row.item.due),
              let handle = GanttDragHandle(period: listing.period, size: frame.size, block: block,
                                           planned: day, deadline: row.item.due) else { return nil }
        return Hit(task: row.item, plot: frame, handle: handle)
    }

    private func candidate(at point: CGPoint) -> GanttDragSession? {
        guard let parent, visibleRect.contains(point) else { return nil }
        let index = row(at: point)
        guard let hit = handle(at: index, parent: parent),
              hit.handle.contains(CGPoint(x: point.x - hit.plot.minX, y: point.y - hit.plot.minY)) else { return nil }
        return GanttDragSession(listingID: parent.listing.id, index: index, task: hit.task, plot: hit.plot, press: point)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let parent, parent.enabled, parent.move != nil, parent.listing.period.zoom != .month,
              let visible = Range(rows(in: visibleRect)) else { return }
        for index in visible {
            guard let hit = handle(at: index, parent: parent) else { continue }
            let rect = hit.handle.rect.offsetBy(dx: hit.plot.minX, dy: hit.plot.minY).intersection(visibleRect)
            if !rect.isEmpty { addCursorRect(rect, cursor: hit.handle.single ? .openHand : .resizeLeftRight) }
        }
    }

    // Intercept only presses inside a real handle. Right-click, Control-click,
    // disclosure buttons, titles and blank timeline areas retain native behavior.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let view = super.hitTest(point)
        if view != nil, let event = NSApp.currentEvent, event.type == .leftMouseDown,
           !event.modifierFlags.contains(.control), candidate(at: convert(point, from: superview)) != nil {
            return self
        }
        return view
    }

    override func mouseDown(with event: NSEvent) {
        cancelDrag()
        tracking = false
        guard !event.modifierFlags.contains(.control), let window,
              let input = candidate(at: convert(event.locationInWindow, from: nil)) else {
            super.mouseDown(with: event)
            return
        }
        tracking = true
        session = input
        cancelOn(NSWindow.didResignKeyNotification, from: window)
        if let clip = enclosingScrollView?.contentView {
            cancelOn(NSView.boundsDidChangeNotification, from: clip)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel]) { [weak self] event in
            guard let self, self.session != nil else { return event }
            if event.type == .scrollWheel {
                self.cancelDrag()
            } else if event.charactersIgnoringModifiers == String(KeyEquivalent.escape.character) {
                self.cancelDrag()
                return nil
            }
            return event
        }
    }

    private func update(_ event: NSEvent) -> GanttDragTarget? {
        guard var input = session, let parent, parent.enabled, parent.move != nil,
              input.matches(parent.listing), plot(at: input.index) == input.plot, event.window === window else {
            cancelDrag()
            return nil
        }
        let point = convert(event.locationInWindow, from: nil)
        let target = input.update(to: point, period: parent.listing.period)
        session = input
        return visibleRect.contains(point) ? target : nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard tracking else { super.mouseDragged(with: event); return }
        guard let target = update(event), let input = session, let parent else {
            preview?.isHidden = true
            return
        }
        if let preview, preview.rootView.target == target { preview.isHidden = false; return }
        let line = parent.listing.lines[input.index]
        let tone = GanttPalette.block(for: line, colorByProject: parent.colorByProject)
        let view = GanttDragPreview(period: parent.listing.period, target: target, deadline: input.task.due,
                                    tone: tone, style: parent.style, scheme: parent.scheme)
        if let preview {
            preview.rootView = view
            preview.isHidden = false
        } else {
            let overlay = NSHostingView(rootView: view)
            overlay.sizingOptions = []
            overlay.frame = input.plot
            addSubview(overlay, positioned: .above, relativeTo: nil)
            preview = overlay
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard tracking else { super.mouseUp(with: event); return }
        tracking = false
        let target = update(event)
        let input = session
        cancelDrag()
        guard let input, let parent else { return }
        if !input.dragging {
            let point = convert(event.locationInWindow, from: nil)
            if visibleRect.contains(point), input.plot.contains(point) { parent.edit(input.task) }
        } else if let target, target.distance != .zero {
            parent.move?(input.task, target.day)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        cancelDrag()
        super.viewWillMove(toWindow: newWindow)
    }

    // Remove only our temporary observers. NSTableView may also observe its
    // clip view to update the virtualized cells during scrolling.
    private func cancelOn(_ name: Notification.Name, from source: AnyObject) {
        let token = NotificationCenter.default.addObserver(forName: name, object: source, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.cancelDrag() }
        }
        observers.append(token)
    }

    func cancelDrag() {
        guard session != nil else { return }
        session = nil
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        preview?.removeFromSuperview()
        preview = nil
    }
}
