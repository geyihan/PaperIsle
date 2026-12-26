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
    let kind: GanttDragKind
    let span: GanttScheduleSpan?
    private(set) var dragging = false

    init(listingID: UUID, index: Int, task: PlanItem, plot: CGRect, press: CGPoint,
         kind: GanttDragKind = .shiftBody, span: GanttScheduleSpan? = nil) {
        self.listingID = listingID
        self.index = index
        self.task = task
        self.plot = plot
        self.press = press
        self.kind = kind
        self.span = span
    }

    mutating func update(to point: CGPoint, period: GanttPeriod) -> GanttDragTarget? {
        if abs(point.x - press.x) >= GanttDragUI.threshold || abs(point.y - press.y) >= GanttDragUI.threshold {
            dragging = true
        }
        guard dragging, plot.contains(point), let planned = task.planned else { return nil }
        return period.dragTarget(x: point.x - plot.minX, width: plot.width, planned: planned, deadline: task.due)
    }

    mutating func updateFourWay(to point: CGPoint, period: GanttPeriod) -> GanttFourWayTarget? {
        if abs(point.x - press.x) >= GanttDragUI.threshold || abs(point.y - press.y) >= GanttDragUI.threshold {
            dragging = true
        }
        guard dragging, plot.contains(point), let span else { return nil }
        guard let raw = period.dragTarget(x: point.x - plot.minX, width: plot.width,
                                          planned: span.startDay, deadline: nil) else { return nil }
        var target = raw.day
        if kind == .shiftBody {
            // Translate by civil days travelled, independent of the point grabbed on a multi-day bar.
            guard let anchor = period.dragTarget(x: press.x - plot.minX, width: plot.width,
                                                 planned: span.startDay, deadline: nil),
                  let shifted = PlanPolicy.calendar.date(byAdding: .day, value: raw.distance - anchor.distance,
                                                        to: span.startDay),
                  (try? PlanPolicy.validateDate(shifted)) != nil else { return nil }
            target = shifted
        }
        return GanttFourWayHitMap.computeTarget(kind: kind, span: span, draggedTo: target)
    }

    func matches(_ listing: GanttListing) -> Bool {
        guard listing.id == listingID, listing.lines.indices.contains(index),
              case .task(let row, _) = listing.lines[index] else { return false }
        let eligible = kind == .moveDue ? row.canMoveDue : row.canMove
        return eligible && row.id == task.id
    }
}

@MainActor final class GanttDragTable: NSTableView {
    private struct Hit {
        let task: PlanItem
        let plot: CGRect
        let map: GanttFourWayHitMap
    }

    private var parent: GanttTable? { (dataSource as? GanttTable.Coordinator)?.parent }
    private var session: GanttDragSession?
    private var preview: NSHostingView<GanttDragPreview>?
    private var dropHint: NSTextField?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var tracking = false

    private func plot(at index: Int) -> CGRect {
        let cell = frameOfCell(atColumn: .zero, row: index)
        let inset = GanttUI.labelWidth(cell.width)
        return CGRect(x: cell.minX + inset, y: cell.minY, width: max(.zero, cell.width - inset), height: cell.height)
    }

    private func hitMap(at index: Int, parent: GanttTable) -> Hit? {
        let listing = parent.listing
        guard parent.enabled, (parent.move != nil || parent.moveFourWay != nil),
              listing.period.zoom != .month,
              listing.lines.indices.contains(index), case .task(let row, _) = listing.lines[index],
              let span = row.scheduleSpan, (row.canMove || row.canMoveDue) else { return nil }
        let frame = plot(at: index)
        guard let map = GanttFourWayHitMap(period: listing.period, size: frame.size, span: span,
                                           canMove: row.canMove, canMoveDue: row.canMoveDue) else { return nil }
        return Hit(task: row.item, plot: frame, map: map)
    }

    private func candidate(at point: CGPoint) -> GanttDragSession? {
        guard let parent, visibleRect.contains(point) else { return nil }
        let index = row(at: point)
        guard let hit = hitMap(at: index, parent: parent) else { return nil }
        let local = CGPoint(x: point.x - hit.plot.minX, y: point.y - hit.plot.minY)
        guard let kind = hit.map.hit(at: local) else { return nil }
        return GanttDragSession(listingID: parent.listing.id, index: index, task: hit.task,
                                plot: hit.plot, press: point, kind: kind, span: hit.map.span)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let parent, parent.enabled, (parent.move != nil || parent.moveFourWay != nil),
              parent.listing.period.zoom != .month,
              let visible = Range(rows(in: visibleRect)) else { return }
        for index in visible {
            guard let hit = hitMap(at: index, parent: parent) else { continue }
            if let bar = hit.map.barRect {
                let rect = bar.offsetBy(dx: hit.plot.minX, dy: hit.plot.minY).intersection(visibleRect)
                if !rect.isEmpty { addCursorRect(rect, cursor: .openHand) }
            }
            if let left = hit.map.leftGrip {
                let rect = left.offsetBy(dx: hit.plot.minX, dy: hit.plot.minY).intersection(visibleRect)
                if !rect.isEmpty { addCursorRect(rect, cursor: .resizeLeftRight) }
            }
            if let right = hit.map.rightGrip {
                let rect = right.offsetBy(dx: hit.plot.minX, dy: hit.plot.minY).intersection(visibleRect)
                if !rect.isEmpty { addCursorRect(rect, cursor: .resizeLeftRight) }
            }
            if let due = hit.map.dueRect {
                let rect = due.offsetBy(dx: hit.plot.minX, dy: hit.plot.minY).intersection(visibleRect)
                if !rect.isEmpty { addCursorRect(rect, cursor: .openHand) }
            }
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

    private func update(_ event: NSEvent) -> GanttFourWayTarget? {
        guard var input = session, let parent, parent.enabled, (parent.move != nil || parent.moveFourWay != nil),
              input.matches(parent.listing), plot(at: input.index) == input.plot, event.window === window else {
            cancelDrag()
            return nil
        }
        let point = convert(event.locationInWindow, from: nil)
        let target = input.updateFourWay(to: point, period: parent.listing.period)
        session = input
        return visibleRect.contains(point) ? target : nil
    }

    private func destination(_ event: NSEvent) -> (Int, PlanBucket)? {
        guard let input = session, input.kind == .shiftBody, input.dragging,
              let parent, parent.regroup != nil, parent.enabled, input.matches(parent.listing) else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let index = row(at: point)
        guard visibleRect.contains(point), let project = parent.listing.dropProject(at: index, for: input.task)
        else { return nil }
        return (index, project)
    }

    private func showDestination(_ index: Int, _ project: PlanBucket) {
        let label = dropHint ?? NSTextField(labelWithString: "")
        label.alignment = .center
        label.drawsBackground = true
        label.backgroundColor = .selectedContentBackgroundColor
        label.textColor = .alternateSelectedControlTextColor
        label.stringValue = "移到项目「\(project.label)」 · 保留排期"
        label.frame = rect(ofRow: index).intersection(visibleRect)
        if label.superview == nil { addSubview(label, positioned: .above, relativeTo: nil) }
        label.isHidden = false
        dropHint = label
    }

    override func mouseDragged(with event: NSEvent) {
        guard tracking else { super.mouseDragged(with: event); return }
        let proposal = update(event)
        if let (index, project) = destination(event) {
            preview?.isHidden = true
            showDestination(index, project)
            return
        }
        dropHint?.isHidden = true
        guard let target = proposal, let input = session, let parent else {
            preview?.isHidden = true
            return
        }
        let displayStart: Date
        let displayEnd: Date?
        switch target.kind {
        case .shiftBody:
            displayStart = target.targetDay
            displayEnd = PlanPolicy.calendar.date(byAdding: .day, value: max(0, target.newDurationDays - 1), to: target.targetDay)
        case .resizeLeft:
            displayStart = target.targetDay
            displayEnd = input.span?.estimatedEnd
        case .resizeRight:
            displayStart = input.span?.startDay ?? target.targetDay
            displayEnd = target.targetDay
        case .moveDue:
            displayStart = target.targetDay
            displayEnd = nil
        }
        let dragTarget = GanttDragTarget(day: displayStart, distance: target.deltaDays, conflict: target.conflict)
        if let preview, preview.rootView.target == dragTarget, preview.rootView.deadline == displayEnd {
            preview.isHidden = false
            return
        }
        let line = parent.listing.lines[input.index]
        let tone = GanttPalette.block(for: line, colorByProject: parent.colorByProject)
        let view = GanttDragPreview(period: parent.listing.period, target: dragTarget, deadline: displayEnd,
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
        let project = destination(event)?.1
        let input = session
        cancelDrag()
        guard let input, let parent else { return }
        if let project {
            parent.regroup?(input.task, project.id)
        } else if !input.dragging {
            let point = convert(event.locationInWindow, from: nil)
            if visibleRect.contains(point), input.plot.contains(point) { parent.edit(input.task) }
        } else if let target, target.deltaDays != .zero {
            if let moveFourWay = parent.moveFourWay {
                moveFourWay(input.task, target)
            } else {
                parent.move?(input.task, target.targetDay)
            }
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
        dropHint?.removeFromSuperview()
        dropHint = nil
        preview?.removeFromSuperview()
        preview = nil
    }
}
