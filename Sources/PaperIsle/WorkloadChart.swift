import SwiftUI

enum WorkloadUI {
    static let title = "工作负荷与延期风险", entry = "工作负荷", symbol = "chart.bar.xaxis"
    static let entryHelp = "按当前来源、客户和分组查看七日负荷与全部待办风险，不受日历日期限制。"
    static let customerHelp = "查看整个客户文件夹及其子项目的工作负荷与延期风险。"
    static let close = "关闭", info = "统计口径", details = "info.circle"
    static let failed = "无法计算工作负荷", stale = "计划已变化，已隐藏原分析"
    static let changed = "重新载入会关闭分析窗口，只更新本机副本。再次打开工作负荷可查看最新结果。"
    static let warning = "exclamationmark.triangle"
    static let capacity = "每日上限", capacityHelp = "仅作用于本窗口。超过上限时标记该日全部待办，不会改动排期。"
    static let horizon = "未来 \(PlanPolicy.weekDays) 天"
    static let chartAction = "点日期查看计划与截止"
    static let chartHelp = "点日期查看当天计划，清除原分类和搜索。再次点选取消日期筛选。"
    static let today = "今天", due = "截止", planned = "计划", over = "超限"
    static let all = "全部待办", flagged = "有风险"
    static let allIcon = "checklist", flaggedIcon = "flag"
    static let search = "搜索任务或项目路径", reset = "清空筛选", clearDay = "清除日期"
    static let empty = "当前范围没有待办", emptyHint = "已完成、已取消和失联任务不计入。"
    static let noMatch = "没有匹配的待办", noRisk = "当前范围没有命中风险条件的待办"
    static let showAll = "查看全部待办", unscheduled = "未排期", open = "打开任务详情"
    static let countsHelp = "按全范围统计，一项任务可命中多个原因。「有风险」按任务去重。"
    static let scopeHelp = "按件时父子任务分别计数，跟随上级的任务计入生效日。分段任务每天只计一项，按小时只计当天各段时长。截止数单列，未排期任务只计截止。"
    static let listHelp = "左侧统计覆盖全部日期。点图表日期后可切换按计划或按截止核对明细。筛选只影响右侧清单，任务件数不代表工时。"
    static let expiredDay = "所选日期已移出七日范围，已清除日期筛选。"
    static let separator = PlanReport.Format.separator
    static let maxWidth: CGFloat = 1_080, maxHeight: CGFloat = 700
    static let sidebar: CGFloat = 154, filterHeight: CGFloat = 29, rowHeight: CGFloat = 52
    static let chartHeight: CGFloat = 57, chartCompact: CGFloat = 34, barWidth: CGFloat = 32
    static let countHeight: CGFloat = 22, barRadius: CGFloat = 4, ticks: [CGFloat] = [4, 3]
    static let faded = 0.60, minScale = 0.8, compactHeight: CGFloat = 590
    static let infoWidth: CGFloat = 374, badgeInset: CGFloat = 6, badgeTint = 0.11
    static let oneLine = 1
    static func limit(_ limit: Int) -> String { "\(capacity) \(limit) 项" }
    static func hoursLimit(_ minutes: Int) -> String { "每日容量 \(PlanTimeModel.formatHours(minutes))" }
    static func number(_ value: Int) -> String { "\(value) 项" }
    static func count(_ label: String, _ value: Int) -> String { "\(label) \(value)" }
    static func excess(_ value: Int) -> String { "超出 \(value) 项" }
    static func excessMinutes(_ minutes: Int) -> String { "超出 \(PlanTimeModel.formatHours(minutes))" }
    static func moves(_ count: Int) -> String { "改期 \(count) 次" }
    static func chartSummary(_ page: WorkloadAnalysis) -> String {
        let deadlines = page.days.reduce(Int.zero) { $0 + $1.due }
        switch page.mode {
        case .count:
            let scheduled = page.days.reduce(Int.zero) { $0 + $1.planned }
            let busy = page.days.filter { $0.isOverloaded(mode: .count, countLimit: page.capacity) }.count
            return "计划 \(scheduled) 项 · 截止 \(deadlines) 项 · 超限 \(busy) 天"
        case .hours:
            let minutes = page.days.reduce(Int.zero) { $0 + $1.plannedMinutes }
            let unestimated = page.days.reduce(Int.zero) { $0 + $1.unestimatedCount }
            let busy = page.days.filter { $0.isOverloaded(mode: .hours, countLimit: page.capacity) }.count
            let unestPart = unestimated > .zero ? " (+\(unestimated)未估时)" : ""
            return "已排 \(PlanTimeModel.formatHours(minutes))\(unestPart) · 截止 \(deadlines) 项 · 超限 \(busy) 天"
        }
    }
}

extension WorkloadAnalysis.Risk {
    var explanation: String {
        switch self {
        case .overdue: "已过截止时刻，任务仍未完成。"
        case .conflict: "计划晚于截止。有具体时刻时比较时刻，只有日期时允许截止当天。"
        case .slipped: "有效计划日在今天之前，任务仍未完成。分段任务按最后一段判断。"
        case .soon: "截止时间在含今天的 \(WorkloadPolicy.soonDays) 个自然日内，尚未逾期。"
        case .repeated: "有原计划的改期累计至少 \(WorkloadPolicy.repeatedMoves) 次，包括提前、延后和清除排期。"
        case .overload: "七日内某天计划的待办超过每日上限，当天全部计划任务都会标记。"
        }
    }
    var symbol: String {
        switch self {
        case .overdue: "clock.badge.exclamationmark"
        case .conflict: "calendar.badge.exclamationmark"
        case .slipped: "calendar.badge.minus"
        case .soon: "hourglass"
        case .repeated: "arrow.triangle.2.circlepath"
        case .overload: "chart.bar.fill"
        }
    }
    var tint: Color {
        switch self {
        case .overdue, .conflict: GanttDragUI.invalid
        case .soon, .slipped, .overload: PlanCalendarLayout.amber
        case .repeated: Ink.accent
        }
    }
}

/// One scale across every day. Deadline counts describe a separate series,
/// so they never add height to the planned task bars.
struct WorkloadChart: View {
    private typealias UI = WorkloadUI
    let page: WorkloadAnalysis
    let compact: Bool
    @Binding var selection: WorkloadSelection

    var body: some View {
        let limitValue = page.mode == .hours ? max(1, page.dailyWorkMinutes) : max(1, page.capacity)
        let peak = max(limitValue, page.days.map { page.mode == .hours ? $0.plannedMinutes : $0.planned }.max() ?? .zero)
        let height = compact ? UI.chartCompact : UI.chartHeight
        HStack(alignment: .bottom, spacing: MistLayout.compact) {
            ForEach(page.days) { day in column(day, scale: height / CGFloat(peak), height: height) }
        }
        .monospacedDigit()
        .lineLimit(UI.oneLine)
    }

    private func column(_ day: WorkloadAnalysis.Day, scale: CGFloat, height: CGFloat) -> some View {
        let selected = selection.day == day.date
        let today = day.date == page.days.first?.date
        let high = day.isOverloaded(mode: page.mode, countLimit: page.capacity)
        let metric = page.mode == .hours ? day.plannedMinutes : day.planned
        let limit = page.mode == .hours ? day.availableMinutes : day.dailyCountLimit
        let topText: String = {
            switch page.mode {
            case .count: return day.planned.formatted()
            case .hours:
                let base = PlanTimeModel.formatHours(day.plannedMinutes)
                return day.unestimatedCount > .zero ? "\(base)+\(day.unestimatedCount)" : base
            }
        }()
        let date = day.date.formatted(Desktop.dateFormat)
        let label = today ? UI.today : date
        let hint: String = {
            var parts = [date]
            switch page.mode {
            case .count:
                parts.append(UI.count(UI.planned, day.planned))
                parts.append(UI.limit(day.dailyCountLimit))
                parts.append(UI.count(UI.due, day.due))
                if high { parts.append(UI.excess(day.planned - day.dailyCountLimit)) }
            case .hours:
                parts.append("已排 \(PlanTimeModel.formatHours(day.plannedMinutes))")
                if day.unestimatedCount > .zero { parts.append("\(day.unestimatedCount) 项未估时") }
                parts.append("可用 \(PlanTimeModel.formatHours(day.availableMinutes))")
                parts.append(UI.count(UI.due, day.due))
                if high && day.plannedMinutes > day.availableMinutes {
                    parts.append(UI.excessMinutes(day.plannedMinutes - day.availableMinutes))
                } else if high {
                    parts.append(UI.over)
                }
            }
            return parts.joined(separator: UI.separator)
        }()
        return Button { selection.toggle(day.date) } label: {
            VStack(spacing: .zero) {
                Text(topText).font(page.mode == .hours ? .callout.weight(.semibold) : .headline)
                    .foregroundStyle(high ? PlanCalendarLayout.amber : Ink.primary)
                    .frame(height: UI.countHeight)
                ZStack(alignment: .bottom) {
                    Color.clear
                    GeometryReader { proxy in
                        Path { path in
                            let y = height - CGFloat(limit) * scale
                            path.move(to: CGPoint(x: .zero, y: y))
                            path.addLine(to: CGPoint(x: proxy.size.width, y: y))
                        }
                        .stroke(Ink.secondary.opacity(UI.faded),
                                style: StrokeStyle(lineWidth: MistLayout.separator, dash: UI.ticks))
                    }
                    if metric > .zero {
                        RoundedRectangle(cornerRadius: UI.barRadius)
                            .fill(high ? PlanCalendarLayout.amber : Ink.accent)
                            .frame(width: UI.barWidth, height: max(2, CGFloat(metric) * scale))
                    }
                }
                .frame(height: height)
                Rectangle().fill(Ink.edge).frame(height: MistLayout.separator)
                HStack(spacing: MistLayout.verticalInset) {
                    Text(today ? UI.today : PlanCalendarLayout.weekday(day.date))
                    Text(date)
                }
                .font(.callout.weight(.medium)).foregroundStyle(today || selected ? Ink.accent : Ink.primary)
                .padding(.top, MistLayout.gap)
                HStack(spacing: MistLayout.verticalInset) {
                    Text(UI.count(UI.due, day.due))
                    if high { Text(UI.over).foregroundStyle(PlanCalendarLayout.amber).bold() }
                }
                .font(.caption).foregroundStyle(Ink.secondary)
                .padding(.top, MistLayout.compact)
            }
            .minimumScaleFactor(UI.minScale)
            .frame(maxWidth: .infinity)
            .padding(.vertical, MistLayout.verticalInset)
            .background(selected ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label).accessibilityValue(hint)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(hint + UI.separator + UI.chartHelp)
    }
}
