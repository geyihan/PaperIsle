import SwiftUI

struct PlannerLoadIndicator: View {
    private enum Metric {
        static let fullRatio = 1.0, fillOpacity = 0.10, trackOpacity = 0.14
        static let buttonPadH: CGFloat = 8, buttonPadV: CGFloat = 4, buttonRadius: CGFloat = 6
        static let popoverWidth: CGFloat = 292, popoverPad: CGFloat = 12, listMaxHeight: CGFloat = 168
        static let scrollThreshold = 5
        static let barWidth: CGFloat = 68, barHeight: CGFloat = 5, dateWidth: CGFloat = 78
        static let rowPadH: CGFloat = 6, rowPadV: CGFloat = 3, rowRadius: CGFloat = 5, rowSpacing: CGFloat = 4, iconSpacing: CGFloat = 2
    }
    private enum Copy {
        static let title = "排期负载", buttonHint = "点击查看每日排期负载详情"
        static let gaugeSymbol = "gauge.with.dots.needle.67percent", alertSymbol = "exclamationmark.triangle.fill"
        static let overloadShort = "%d天超载", totalPrefix = "总计", separator = " · "
        static let unestimated = "未估时 %d 项", overloaded = "超载 %d 天"
        static let footnote = "仅统计当前筛选下的未完成排期，分段按日计算。"
    }

    let load: PlannerVisibleCapacity
    @UIState private var isPopoverPresented = false

    var body: some View {
        Button { isPopoverPresented.toggle() } label: {
            ViewThatFits(in: .horizontal) { wideLabel; compactLabel }
                .padding(.horizontal, Metric.buttonPadH).padding(.vertical, Metric.buttonPadV)
                .background(statusColor.opacity(Metric.fillOpacity), in: RoundedRectangle(cornerRadius: Metric.buttonRadius))
        }
        .buttonStyle(.plain)
        .help(summaryText)
        .accessibilityLabel(Copy.title)
        .accessibilityValue(summaryText)
        .accessibilityHint(Copy.buttonHint)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) { popoverContent }
    }

    private var wideLabel: some View {
        HStack(spacing: MistLayout.compact) {
            Image(systemName: Copy.gaugeSymbol).foregroundStyle(statusColor)
            Text(compactTotal).font(.caption.monospacedDigit()).foregroundStyle(Color.primary)
            if load.overloadedDays > .zero {
                Text(String(format: Copy.overloadShort, load.overloadedDays)).font(.caption2.weight(.semibold)).foregroundStyle(Color.red)
            }
            if hasAlert { Image(systemName: Copy.alertSymbol).font(.caption2).foregroundStyle(Color.orange) }
        }.fixedSize()
    }

    private var compactLabel: some View {
        HStack(spacing: Metric.iconSpacing) {
            Image(systemName: Copy.gaugeSymbol).foregroundStyle(statusColor)
            if hasAlert { Image(systemName: Copy.alertSymbol).font(.caption2).foregroundStyle(Color.orange) }
        }.fixedSize()
    }

    var popoverContent: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Label(Copy.title, systemImage: Copy.gaugeSymbol).font(.headline).foregroundStyle(statusColor)
                Spacer()
                Text("\(Copy.totalPrefix) \(compactTotal)").font(.subheadline.monospacedDigit().weight(.medium))
            }
            if load.unestimatedCount > .zero || load.overloadedDays > .zero {
                HStack(spacing: MistLayout.gap) {
                    if load.unestimatedCount > .zero {
                        Label(String(format: Copy.unestimated, load.unestimatedCount), systemImage: Copy.alertSymbol).foregroundStyle(Color.orange)
                    }
                    if load.overloadedDays > .zero {
                        Text(String(format: Copy.overloaded, load.overloadedDays)).fontWeight(.semibold).foregroundStyle(Color.red)
                    }
                }.font(.caption)
            }
            if let warning = load.warning {
                Label(warning, systemImage: Copy.alertSymbol).font(.caption).foregroundStyle(Color.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if load.days.count > Metric.scrollThreshold {
                ScrollView { dayRows }.frame(maxHeight: Metric.listMaxHeight)
            } else {
                dayRows
            }
            Text(Copy.footnote).font(.caption2).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(Metric.popoverPad).frame(width: Metric.popoverWidth)
    }

    private var dayRows: some View { VStack(spacing: Metric.rowSpacing) { ForEach(load.days) { dayRow($0) } } }

    private func dayRow(_ day: DayCapacitySummary) -> some View {
        let fraction = day.loadFraction
        let color: Color = day.isOverloaded ? .red : (day.loadRatio >= Metric.fullRatio ? .orange : Ink.accent)
        return HStack(spacing: MistLayout.compact) {
            Text(day.date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).weekday(.abbreviated)))
                .font(.caption.monospacedDigit()).foregroundStyle(day.isOverloaded ? Color.red : Ink.secondary)
                .frame(width: Metric.dateWidth, alignment: .leading)
            ZStack(alignment: .leading) {
                Capsule().fill(Ink.secondary.opacity(Metric.trackOpacity))
                Capsule().fill(color).frame(width: Metric.barWidth * fraction)
            }.frame(width: Metric.barWidth, height: Metric.barHeight)
            Spacer(minLength: Metric.rowSpacing)
            Text(day.compactLabel).font(.caption.monospacedDigit().weight(day.isOverloaded ? .semibold : .regular))
                .foregroundStyle(day.isOverloaded ? Color.red : Color.primary)
        }
        .padding(.horizontal, Metric.rowPadH).padding(.vertical, Metric.rowPadV)
        .background(day.isOverloaded ? Color.red.opacity(Metric.fillOpacity) : .clear, in: RoundedRectangle(cornerRadius: Metric.rowRadius))
        .help(day.tooltip)
        .accessibilityElement(children: .combine)
        .accessibilityValue(day.tooltip)
    }

    private var compactTotal: String {
        switch load.mode {
        case .hours: return "\(PlanTimeModel.formatMinutes(load.scheduledMinutes))/\(PlanTimeModel.formatMinutes(load.availableMinutes))"
        case .count: return "\(load.scheduledCount)/\(load.countLimit)"
        }
    }
    private var hasAlert: Bool { load.unestimatedCount > .zero || load.warning != nil }
    private var statusColor: Color {
        if load.overloadedDays > .zero { return .red }
        return load.days.contains { $0.loadRatio >= Metric.fullRatio } ? .orange : Ink.accent
    }
    private var summaryText: String {
        ["\(Copy.title) \(compactTotal)",
         load.overloadedDays > .zero ? String(format: Copy.overloaded, load.overloadedDays) : nil,
         load.unestimatedCount > .zero ? String(format: Copy.unestimated, load.unestimatedCount) : nil,
         load.warning].compactMap { $0 }.joined(separator: Copy.separator)
    }
}
