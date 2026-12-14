import SwiftUI

enum GanttDragUI {
    static let menu = "调整计划日…"
    static let hint = "右键调整计划日，或聚焦后按 Control + 回车"
    static let handleHint = "拖动单日色块或区间左侧把手调整计划日，截止时间不变。"
    static let threshold: CGFloat = 3
    static let grip: CGFloat = 16, gripLine: CGFloat = 2, gripGap: CGFloat = 4, gripHeight: CGFloat = 12
    static let labelPadding: CGFloat = 8, outline: CGFloat = 2
    static let veil = 0.84, tint = 0.20
    static let invalid = Color(PaperSwatch(0xAC2524, 0xFFB4AC, plain: (0xB32320, 0xFFB4AC)))

    static func label(_ target: GanttDragTarget) -> String {
        let date = GanttUI.shortDate(target.day)
        let delta = target.distance
        let change = delta > .zero ? "推迟 \(delta) 天" : (delta < .zero ? "提前 \(-delta) 天" : "原计划日")
        let issue = target.conflict ? " · 超过截止日" : ""
        return date + GanttUI.separator + change + issue
    }
}

struct GanttDragTarget: Equatable {
    let day: Date
    let distance: Int
    let conflict: Bool
}

/// Share geometry between the canvas, cursor and AppKit hit testing. The
/// start of a clipped window is not a plan date and must never be draggable.
struct GanttDragHandle {
    private typealias UI = GanttDragUI
    let block: GanttBlock
    let rect: CGRect
    let single: Bool

    init?(period: GanttPeriod, size: CGSize, block: GanttBlock, planned: Date, deadline: Date?) {
        guard period.zoom != .month, !block.clippedStart, let start = period.position(of: planned),
              size.width.isFinite, size.width > .zero else { return nil }
        self.block = block
        single = deadline == nil || deadline.flatMap(period.position) == start
        var rect = block.rect
        if !single {
            // A narrow week column may have less than a full grip of space.
            // Keep the entire hit area inside the original day.
            let dayWidth = size.width / CGFloat(period.dayBands.count)
            let remaining = start * size.width + dayWidth * GanttUI.mid - rect.minX
            guard remaining > .zero else { return nil }
            rect.size.width = min(UI.grip, remaining, rect.width)
        }
        self.rect = rect
    }

    func contains(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite && rect.contains(point) && block.path.contains(point)
    }

    func draw(in context: inout GraphicsContext) {
        guard !single else { return }
        let gap = min(UI.gripGap, rect.width * GanttUI.mid)
        let stroke = min(UI.gripLine, gap * GanttUI.mid)
        let height = min(UI.gripHeight, rect.height)
        for offset in [-gap * GanttUI.mid, gap * GanttUI.mid] {
            let mark = CGRect(x: rect.midX + offset - stroke * GanttUI.mid,
                              y: rect.midY - height * GanttUI.mid, width: stroke, height: height)
            context.fill(Path(roundedRect: mark, cornerRadius: stroke * GanttUI.mid),
                         with: .color(GanttPalette.onBlock))
        }
    }
}

struct GanttDragPreview: View {
    private typealias UI = GanttDragUI
    let period: GanttPeriod
    let target: GanttDragTarget
    let deadline: Date?
    let tone: Color
    let style: PaperStyle
    let scheme: ColorScheme

    var body: some View {
        Canvas { context, size in
            guard let block = GanttBlock(period: period, size: size, planned: target.day,
                                         deadline: target.conflict ? nil : deadline),
                  let position = period.position(of: target.day) else { return }
            let color = target.conflict ? UI.invalid : tone
            context.fill(block.path, with: .color(color.opacity(UI.tint)))
            context.stroke(block.path, with: .color(color), lineWidth: UI.outline)
            let label = context.resolve(Text(verbatim: UI.label(target)).font(.callout.bold().monospacedDigit())
                .foregroundColor(GanttPalette.onBlock))
            let word = label.measure(in: size)
            let width = min(size.width, word.width + UI.labelPadding + UI.labelPadding)
            let x = position * size.width
            let right = x + UI.labelPadding
            let preferred = right + width <= size.width ? right : x - width - UI.labelPadding
            let box = CGRect(x: max(.zero, min(size.width - width, preferred)), y: block.rect.minY,
                             width: width, height: block.rect.height)
            context.fill(Path(roundedRect: box, cornerRadius: GanttUI.radius), with: .color(color))
            context.draw(label, at: CGPoint(x: box.midX, y: box.midY))
            let line = CGRect(x: x - UI.outline * GanttUI.mid, y: .zero, width: UI.outline, height: size.height)
            context.fill(Path(line), with: .color(color))
        }
        .background(Ink.sheet.opacity(UI.veil))
        .environment(\.paperStyle, style).environment(\.colorScheme, scheme)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
