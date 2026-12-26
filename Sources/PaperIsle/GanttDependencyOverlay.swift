import AppKit
import SwiftUI

/// Click-transparent AppKit overlay synchronized with `NSTableView` scroll offset
/// to draw cross-row orthogonal dependency arrows without breaking cell recycling.
@MainActor
final class GanttDependencyOverlayView: NSView {
    struct Segment {
        let fromPoint: CGPoint
        let toPoint: CGPoint
        let violated: Bool
        let sequential: Bool
    }

    var listing: GanttListing? { didSet { needsDisplay = true } }
    var graph: GanttDependencyGraph? { didSet { needsDisplay = true } }
    var showDependencies = true { didSet { isHidden = !showDependencies; needsDisplay = true } }
    var showSequential = true { didSet { needsDisplay = true } }
    var scrollOffsetY: CGFloat = .zero { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard showDependencies, let listing, let graph, !graph.edges.isEmpty else { return }
        let totalWidth = bounds.width
        let leftWidth = GanttUI.labelWidth(totalWidth)
        let plotWidth = max(.zero, totalWidth - leftWidth)
        guard plotWidth > .zero else { return }

        let segments = Self.visibleSegments(
            listing: listing, graph: graph, includeSequential: showSequential,
            leftWidth: leftWidth, plotWidth: plotWidth, rowHeight: GanttUI.row,
            scrollOffsetY: scrollOffsetY
        )
        guard !segments.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.saveGState()
        ctx.clip(to: CGRect(x: leftWidth, y: .zero, width: plotWidth, height: bounds.height))

        let normalColor = NSColor.secondaryLabelColor.withAlphaComponent(0.65).cgColor
        let seqColor = NSColor.secondaryLabelColor.withAlphaComponent(0.45).cgColor
        let conflictColor = NSColor.systemOrange.cgColor

        for seg in segments {
            let color = seg.violated ? conflictColor : (seg.sequential ? seqColor : normalColor)
            ctx.setStrokeColor(color)
            ctx.setFillColor(color)
            ctx.setLineWidth(seg.violated ? 1.5 : 1.0)
            if seg.sequential && !seg.violated {
                ctx.setLineDash(phase: 0, lengths: [3, 2])
            } else {
                ctx.setLineDash(phase: 0, lengths: [])
            }

            let path = Self.orthogonalPath(from: seg.fromPoint, to: seg.toPoint, rowHeight: GanttUI.row)
            ctx.addPath(path)
            ctx.strokePath()

            // Solid 5 pt triangular arrowhead pointing right into successor start.
            ctx.setLineDash(phase: 0, lengths: [])
            let tip = seg.toPoint
            let arrow = CGMutablePath()
            arrow.move(to: tip)
            arrow.addLine(to: CGPoint(x: tip.x - 5, y: tip.y - 3.2))
            arrow.addLine(to: CGPoint(x: tip.x - 5, y: tip.y + 3.2))
            arrow.closeSubpath()
            ctx.addPath(arrow)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    static func visibleSegments(
        listing: GanttListing,
        graph: GanttDependencyGraph,
        includeSequential: Bool,
        leftWidth: CGFloat,
        plotWidth: CGFloat,
        rowHeight: CGFloat,
        scrollOffsetY: CGFloat
    ) -> [Segment] {
        var rowInfo = [UUID: (index: Int, row: GanttProjection.Row)]()
        for (index, line) in listing.lines.enumerated() {
            if case .task(let row, _) = line {
                rowInfo[row.id] = (index, row)
            }
        }
        let period = listing.period
        let plotSize = CGSize(width: plotWidth, height: rowHeight)
        let cal = PlanPolicy.calendar

        var result = [Segment]()
        for edge in graph.edges {
            if edge.origin == .omniSequential && !includeSequential { continue }
            guard let pred = rowInfo[edge.predecessorID], let succ = rowInfo[edge.successorID] else { continue }
            guard let predSpan = pred.row.scheduleSpan, let succSpan = succ.row.scheduleSpan,
                  !predSpan.conflict, !succSpan.conflict else { continue }

            let predBlock = GanttBlock(period: period, size: plotSize, planned: predSpan.startDay, deadline: predSpan.estimatedEnd)
            let succBlock = GanttBlock(period: period, size: plotSize, planned: succSpan.startDay, deadline: succSpan.estimatedEnd)
            guard let pRect = predBlock?.rect, let sRect = succBlock?.rect else { continue }

            let fromY = CGFloat(pred.index) * rowHeight + rowHeight * 0.5 - scrollOffsetY
            let toY = CGFloat(succ.index) * rowHeight + rowHeight * 0.5 - scrollOffsetY
            let fromX = leftWidth + pRect.maxX
            let toX = leftWidth + sRect.minX

            let violated = cal.compare(predSpan.estimatedEnd, to: succSpan.startDay, toGranularity: .day) != .orderedAscending
            result.append(Segment(
                fromPoint: CGPoint(x: fromX, y: fromY),
                toPoint: CGPoint(x: toX, y: toY),
                violated: violated,
                sequential: edge.origin == .omniSequential
            ))
        }
        return result
    }

    nonisolated static func orthogonalPath(from start: CGPoint, to end: CGPoint, rowHeight: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let stub: CGFloat = 8
        path.move(to: start)
        if end.x >= start.x + stub * 2 {
            let midX = start.x + stub
            path.addLine(to: CGPoint(x: midX, y: start.y))
            path.addLine(to: CGPoint(x: midX, y: end.y))
            path.addLine(to: end)
        } else {
            let outX = start.x + stub
            let midY = start.y < end.y ? end.y - rowHeight * 0.45 : end.y + rowHeight * 0.45
            let inX = end.x - stub
            path.addLine(to: CGPoint(x: outX, y: start.y))
            path.addLine(to: CGPoint(x: outX, y: midY))
            path.addLine(to: CGPoint(x: inX, y: midY))
            path.addLine(to: CGPoint(x: inX, y: end.y))
            path.addLine(to: end)
        }
        return path
    }
}
