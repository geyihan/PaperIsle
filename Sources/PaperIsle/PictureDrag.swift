import AppKit
import IsleCore

/// No intermediate Markdown writes. Mouse-up validates the original revision
/// again and commits one native undo group, just like the size menu.
struct PictureDrag {
    static let move = "移动正文图片"
    static let handle: CGFloat = 20
    static let dot: CGFloat = 9
    private static let threshold: CGFloat = 4
    private static let stroke: CGFloat = 2
    private static let dash: [CGFloat] = [5, 3]

    let revision: UUID
    let range: NSRange
    let frame: NSRect
    let start: NSPoint
    var resizing: Bool {
        start.x >= frame.maxX - Self.handle && start.y >= frame.maxY - Self.handle
    }

    enum Operation { case select, width(Int), move(Int, CGFloat) }
    private(set) var operation = Operation.select

    static func drawHandle(_ frame: NSRect) {
        let area = NSRect(x: frame.maxX - dot, y: frame.maxY - dot, width: dot, height: dot)
        let grip = NSBezierPath(ovalIn: area)
        NSColor.controlAccentColor.setFill()
        grip.fill()
        NSColor.textBackgroundColor.setStroke()
        grip.stroke()
    }

    @MainActor mutating func update(at point: NSPoint, in view: MarkdownTextView) {
        guard point.x.isFinite, point.y.isFinite else { return }
        let dx = point.x - start.x, dy = point.y - start.y
        guard hypot(dx, dy) >= Self.threshold else { operation = .select; return }
        if resizing {
            let raw = min(frame.width + dx, PictureLayout.width)
            operation = .width(max(NoteImage.widthRange.lowerBound, Int(max(.zero, raw).rounded())))
            return
        }
        guard let manager = view.layoutManager, let storage = view.textStorage else { return }
        let position = view.characterIndexForInsertion(at: point)
        guard position >= .zero, position <= storage.length else { return }
        let line = storage.mutableString.lineRange(for: NSRange(location: position, length: .zero))
        if line.location == storage.length {
            operation = .move(line.location, manager.extraLineFragmentRect.minY + view.textContainerOrigin.y)
            return
        }
        let first = manager.glyphIndexForCharacter(at: line.location)
        let last = manager.glyphIndexForCharacter(at: NSMaxRange(line) - 1)
        let top = manager.lineFragmentRect(forGlyphAt: first, effectiveRange: nil).minY + view.textContainerOrigin.y
        let bottom = manager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil).maxY + view.textContainerOrigin.y
        operation = point.y < (top + bottom) * PictureLayout.center ? .move(line.location, top) : .move(NSMaxRange(line), bottom)
    }

    func draw(in bounds: NSRect) {
        NSColor.controlAccentColor.setStroke()
        let path: NSBezierPath
        switch operation {
        case .select: return
        case .width(let width):
            let height = frame.height * CGFloat(width) / max(1, frame.width)
            path = NSBezierPath(rect: NSRect(origin: frame.origin, size: .init(width: CGFloat(width), height: height)))
            path.setLineDash(Self.dash, count: Self.dash.count, phase: .zero)
        case .move(_, let y):
            path = NSBezierPath()
            path.move(to: NSPoint(x: bounds.minX, y: y))
            path.line(to: NSPoint(x: bounds.maxX, y: y))
        }
        path.lineWidth = Self.stroke
        path.stroke()
    }
}
