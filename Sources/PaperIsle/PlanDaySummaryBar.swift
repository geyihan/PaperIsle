import SwiftUI

/// Compact 36 pt single-day summary bar that replaces the 5-card `PlanSummary`
/// in day view by default while keeping expansion one click away.
struct PlanDaySummaryBar: View {
    let stats: PlanStats
    let capacity: DayCapacitySummary?
    let onExpand: () -> Void

    private enum Layout {
        static let height: CGFloat = 36
        static let barWidth: CGFloat = 52
        static let barHeight: CGFloat = 4
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ControlLayout.radius, style: .continuous)
        HStack(spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.gap) {
                Text("计划完成")
                    .foregroundStyle(Ink.secondary)
                Text(stats.total > .zero ? "\(stats.finished)/\(stats.total)" : PlanCalendarLayout.valueMissing)
                    .fontWeight(.medium)
                    .monospacedDigit()
                GeometryReader { geo in
                    Capsule().fill(Ink.completionTrack)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Ink.completion)
                                .frame(width: geo.size.width * stats.fraction)
                        }
                }
                .frame(width: Layout.barWidth, height: Layout.barHeight)
                .accessibilityHidden(true)
            }

            .accessibilityElement(children: .combine)
            .accessibilityLabel("计划完成")
            .accessibilityValue("\(stats.finished) 项，共 \(stats.total) 项")

            if let capacity {
                Text("·").foregroundStyle(Ink.secondary)
                capacityPill(capacity)
                    .accessibilityLabel(capacity.isOverloaded ? "今日容量，已超限" : "今日容量")
                    .accessibilityValue(Text(capacity.tooltip))
            }

            if stats.extras > .zero {
                Text("·").foregroundStyle(Ink.secondary)
                Text("临时 +\(stats.extras)")
                    .foregroundStyle(PlanCalendarLayout.amber)
                    .monospacedDigit()
            }

            Spacer(minLength: .zero)

            Button(action: onExpand) {
                HStack(spacing: MistLayout.compact) {
                    Text("展开详情")
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .foregroundStyle(Ink.accent)
            }
            .buttonStyle(.plain)
            .help("展开完整五卡片统计")
        }
        .font(.callout)
        .padding(.horizontal, MistLayout.interval)
        .frame(height: Layout.height)
        .background(Ink.sheet, in: shape)
        .overlay { shape.strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false) }
    }

    @ViewBuilder
    private func capacityPill(_ summary: DayCapacitySummary) -> some View {
        let label: String = {
            switch summary.mode {
            case .hours:
                let scheduled = PlanTimeModel.formatHours(summary.scheduledMinutes)
                let avail = PlanTimeModel.formatHours(summary.availableMinutes)
                let extra = summary.unestimatedCount > .zero ? " (+\(summary.unestimatedCount)未估时)" : ""
                return "已排 \(scheduled) / 可用 \(avail)\(extra)"
            case .count:
                return "已排 \(summary.scheduledCount) / 上限 \(summary.dailyCountLimit) 项"
            }
        }()
        let text = Text(label).monospacedDigit().lineLimit(1)
        if summary.isOverloaded {
            text
                .foregroundStyle(PlanCalendarLayout.amber)
                .fontWeight(.medium)
                .padding(.horizontal, MistLayout.gap)
                .padding(.vertical, 2)
                .background(PlanCalendarLayout.amber.opacity(0.14), in: Capsule())
                .help(summary.tooltip)
        } else {
            text
                .foregroundStyle(Ink.secondary)
                .help(summary.tooltip)
        }
    }
}
