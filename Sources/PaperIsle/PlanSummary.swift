import SwiftUI

/// All five values come from the same filtered, de-duplicated task snapshot.
/// Temporary work is visible without contributing to the planned fraction.
struct PlanSummary: View {
    let stats: PlanStats
    var onCollapse: (() -> Void)? = nil
    @Environment(\.paperStyle) private var paperStyle
    private var plain: Bool { paperStyle == .plain }

    private enum Layout {
        static let height: CGFloat = 96
        static let plainHeight: CGFloat = 102
        static let titleHeight: CGFloat = 17
        static let numberHeight: CGFloat = 33
        static let plainNumberHeight: CGFloat = 39
        static let leadValue: CGFloat = 30
        static let supportingValue: CGFloat = 23
        static let noteHeight: CGFloat = 19
        static let trackHeight: CGFloat = 5
        static let maxInset: CGFloat = 18
        static let insetRatio = 0.015
        static let planWidth = 0.26
        static let timeWidth = 0.22
        static let movesWidth = 0.16
        static let extraWidth = 0.17
        static let minimumScale = 0.89
        static let captionScale = 0.84
        static let unit = "项"
        static let times = "次"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PlanCalendarLayout.frameRadius, style: .continuous)
        GeometryReader { area in
            let width = area.size.width
            let inset = min(Layout.maxInset, width * Layout.insetRatio)
            HStack(spacing: .zero) {
                cell("计划内完成", number: stats.total > .zero ? String(stats.finished) : PlanCalendarLayout.valueMissing,
                     unit: stats.total > .zero ? "/ \(stats.total) 项" : nil,
                     note: plannedNote, inset: inset, first: true)
                    .frame(width: width * Layout.planWidth)
                cell("按时完成", number: String(stats.onTime), unit: Layout.unit,
                     note: timingNote, inset: inset)
                    .frame(width: width * Layout.timeWidth)
                cell("改期次数", number: String(stats.postponed), unit: Layout.times,
                     note: stats.postponed == .zero ? "暂无改期" : "详情含改期记录", inset: inset)
                    .frame(width: width * Layout.movesWidth)
                cell("临时完成", number: String(stats.extras), unit: Layout.unit,
                     note: temporaryNote, inset: inset, extra: true)
                    .frame(width: width * Layout.extraWidth)
                cell("计划完成率", number: stats.rate, unit: nil,
                     note: stats.total == .zero ? "暂无计划内任务" : "", inset: inset, rate: true)
            }
        }
        .frame(height: plain ? Layout.plainHeight : Layout.height)
        .background(Ink.sheet, in: shape)
        .overlay { shape.strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false) }
        .overlay(alignment: .topTrailing) {
            if let onCollapse {
                Button(action: onCollapse) {
                    HStack(spacing: 2) {
                        Text("收起")
                        Image(systemName: "chevron.up").font(.caption2)
                    }
                    .font(.caption)
                    .foregroundStyle(Ink.accent)
                    .padding(.horizontal, MistLayout.gap)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
                .help("折叠为单行摘要条")
                .padding(4)
            }
        }
        .monospacedDigit()
    }

    private var plannedNote: String {
        let counts = "进行中 \(stats.running) · 未开始 \(stats.waiting)"
        guard stats.cancelled > .zero else { return counts }
        return counts + " · 取消 \(stats.cancelled)"
    }

    private var timingNote: String {
        if stats.unknownTime > .zero {
            return "晚 \(stats.late) 项 · 时间未知 \(stats.unknownTime)"
        }
        return stats.finished == .zero ? "暂无已完成计划" : "\(stats.late) 项晚完成"
    }

    private var temporaryNote: String {
        stats.unplanned == .zero ? "计划外工作" : "共 \(stats.unplanned) 项，单独统计"
    }

    private func cell(_ title: String, number: String, unit: String?, note: String,
                      inset: CGFloat, first: Bool = false, extra: Bool = false, rate: Bool = false) -> some View {
        let emphasis = first || rate
        let plainValue = emphasis ? Layout.leadValue : Layout.supportingValue
        return VStack(alignment: .leading, spacing: .zero) {
            HStack(spacing: MistLayout.verticalInset) {
                if extra {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(PlanCalendarLayout.amber)
                }
                Text(title).font(.callout).foregroundStyle(extra ? PlanCalendarLayout.amber : Ink.secondary)
            }
            .frame(height: Layout.titleHeight)
            HStack(alignment: .firstTextBaseline, spacing: MistLayout.gap) {
                Text(number).font(.system(size: plain ? plainValue : PlannerLayout.statValue, weight: .medium))
                    .foregroundStyle(rate && !plain ? Ink.accent : Ink.primary)
                if let unit { Text(unit).font(.body).foregroundStyle(Ink.secondary) }
            }
            .lineLimit(PlanCalendarLayout.secondaryLines).minimumScaleFactor(Layout.minimumScale)
            .frame(height: plain ? Layout.plainNumberHeight : Layout.numberHeight)
            if first {
                track
            } else {
                Color.clear.frame(height: Layout.trackHeight)
            }
            Group {
                if rate && stats.total > .zero {
                    track
                } else {
                    Text(note).font(.caption).foregroundStyle(Ink.secondary)
                        .lineLimit(PlanCalendarLayout.secondaryLines).minimumScaleFactor(Layout.captionScale)
                        .help(note)
                }
            }
            .frame(height: Layout.noteHeight)
        }
        .padding(.horizontal, inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            if !first { Rectangle().fill(Ink.edge).frame(width: MistLayout.separator) }
        }
        .accessibilityElement(children: .combine)
    }

    private var track: some View {
        GeometryReader { line in
            Capsule().fill(Ink.completionTrack)
                .overlay(alignment: .leading) {
                    Capsule().fill(Ink.completion).frame(width: line.size.width * stats.fraction)
                }
        }
        .frame(height: Layout.trackHeight).accessibilityHidden(true)
    }
}
