import SwiftUI

/// Use a legible foreground for each appearance, even in the mist theme.
/// Project colors are categorical, never a scale for elapsed time or effort.
enum GanttPalette {
    static let primary = Color(PaperSwatch(0x107869, 0x64D4B9, plain: (0x3563D1, 0x92B5FF)))
    static let onBlock = pair(0xFFFFFF, 0x10202A)
    static let summary = Color(PaperSwatch(0x345956, 0xACCDCA, plain: (0x455574, 0xBDC9E2)))
    static let group = Color(PaperSwatch(0xEDF5F4, 0x203437, plain: (0xF4F6FB, 0x232832)))
    static let weekend = Color(PaperSwatch(0xEDF4F3, 0x253537, plain: (0xF2F4F9, 0x282B31)))
    static let projects = [
        pair(0x7651C2, 0xC5ACFF),
        pair(0x337052, 0x86D4AA),
        pair(0xB24468, 0xFFABC3),
        pair(0x216D99, 0x90D6F9),
        pair(0xA54F22, 0xFBB58D),
        primary
    ]

    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(PaperSwatch(light, dark, plain: (light, dark)))
    }

    static func projectColor(_ key: String) -> Color {
        PlanPaletteChoice.pick(key, from: projects, fallback: primary)
    }

    static func block(for line: GanttLine, colorByProject: Bool) -> Color {
        guard colorByProject else { return primary }
        switch line {
        case .project(let project, _): return projectColor(project.id)
        case .task(let row, _): return projectColor(GanttProjection.projectKey(for: row.item))
        }
    }
}

/// Use the same deterministic choice for Gantt projects and weekly labels.
/// Swift hashValue would reassign colors on every launch.
enum PlanPaletteChoice {
    private static let offset: UInt32 = 2_166_136_261, prime: UInt32 = 16_777_619

    static func pick<Value>(_ key: String, from palette: [Value], fallback: Value) -> Value {
        guard !key.isEmpty, !palette.isEmpty else { return fallback }
        let hash = key.utf8.reduce(offset) { ($0 ^ UInt32($1)) &* prime }
        return palette[Int(hash) % palette.count]
    }
}

/// A date-only mark occupies its own civil day. Its drawing rectangle is
/// separate from the schedule, which never acquires an invented deadline.
struct GanttBlock {
    private typealias UI = GanttUI
    let rect: CGRect
    let clippedStart: Bool
    let clippedEnd: Bool

    init?(period: GanttPeriod, size: CGSize, planned: Date?, deadline: Date?, summary: Bool = false) {
        guard size.width.isFinite, size.height.isFinite, size.width > .zero, size.height > .zero,
              let planned, let span = period.span(from: planned, to: deadline ?? planned) else { return nil }
        clippedStart = planned < period.interval.start
        clippedEnd = (deadline ?? planned) >= period.interval.end
        let left = span.lowerBound * size.width, right = span.upperBound * size.width
        let padding = min(UI.blockInset, max(.zero, (right - left - UI.radius) * UI.mid))
        let start = clippedStart ? left : left + padding
        let end = clippedEnd ? right : right - padding
        let height = min(size.height, summary ? UI.projectBar : UI.bar)
        guard end > start else { return nil }
        rect = CGRect(x: start, y: (size.height - height) * UI.mid, width: end - start, height: height)
    }

    var path: Path {
        let radius = min(UI.radius, rect.width * UI.mid, rect.height * UI.mid)
        let left = clippedStart ? CGFloat.zero : radius, right = clippedEnd ? CGFloat.zero : radius
        return Path(roundedRect: rect, cornerRadii: .init(topLeading: left, bottomLeading: left,
                                                          bottomTrailing: right, topTrailing: right))
    }

    /// Summary brackets end only at real boundaries, including when the
    /// visible segment is a small part of a project spanning multiple pages.
    var bracket: Path {
        let r = rect
        let cap = min(r.width * UI.mid, UI.capHeight)
        return Path { shape in
            shape.move(to: CGPoint(x: r.minX, y: r.minY))
            shape.addLine(to: CGPoint(x: r.maxX, y: r.minY))
            shape.addLine(to: CGPoint(x: r.maxX, y: r.maxY + (clippedEnd ? .zero : cap)))
            shape.addLine(to: CGPoint(x: r.maxX - cap, y: r.maxY))
            shape.addLine(to: CGPoint(x: r.minX + cap, y: r.maxY))
            shape.addLine(to: CGPoint(x: r.minX, y: r.maxY + (clippedStart ? .zero : cap)))
            shape.closeSubpath()
        }
    }
}

struct GanttCaption {
    enum Position { case inside, after, before }
    private typealias UI = GanttUI
    let position: Position
    let available: CGFloat

    init?(target: CGRect, width: CGFloat, textWidth: CGFloat, allowInside: Bool, grip: CGFloat = .zero) {
        guard width.isFinite, width > .zero, textWidth.isFinite, textWidth > .zero,
              grip.isFinite, grip >= .zero,
              target.minX.isFinite, target.maxX.isFinite, target.size.width > .zero,
              target.minX >= .zero, target.maxX <= width else { return nil }
        let inset = UI.labelGap + UI.labelGap
        let inside = allowInside ? target.width - inset - grip - grip : .zero
        let after = width - target.maxX - inset, before = target.minX - inset
        if inside >= min(textWidth, UI.preferredLabel) {
            position = .inside
            available = inside
        } else if after >= textWidth {
            position = .after
            available = after
        } else if before >= textWidth {
            position = .before
            available = before
        } else {
            let widest = max(inside, after, before)
            guard widest >= UI.minimumLabel else { return nil }
            position = widest == inside ? .inside : (widest == after ? .after : .before)
            available = widest
        }
    }
}
