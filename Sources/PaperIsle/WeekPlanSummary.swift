import SwiftUI
import OSLog

struct WeekPlanSummary: View {
    let stats: PlanStats
    let rows: [PlanItem]
    let start: Date
    let edit: (PlanItem) -> Void
    var hierarchy: PlannerListHierarchy = .empty
    var dayCapacities: [Date: DayCapacitySummary] = [:]
    var runningIDs: Set<UUID> = []
    var today: Date = .now
    var conflicts = WeekConflictSummary()
    var selection: WeekPlanBreakdown?
    var onSelect: ((WeekPlanBreakdown?) -> Void)?
    var reflect: (() -> Void)?
    var showGoals: (() -> Void)?
    var confirmation: WeekConfirmationContext?

    private typealias Style = WeekPlanStyle
    private enum Layout {
        static let height: CGFloat = 112, inset: CGFloat = 16, narrowInset: CGFloat = 10
        static let minimumWidth = PlannerLayout.weekSummaryMinimum, wide: CGFloat = 1000
        static let mainShare: CGFloat = 0.27, middleShare: CGFloat = 0.165
        // Leave a complete group of metrics visible before the first horizontal scroll.
        static func scrollingWidth(for available: CGFloat) -> CGFloat {
            let throughExtra = mainShare + middleShare * 3
            let throughOverdue = mainShare + middleShare * 2
            let share = available >= minimumWidth * throughExtra ? throughExtra : throughOverdue
            return max(minimumWidth, available / share)
        }
        static let titleSize: CGFloat = 12, mainSize: CGFloat = 29, middleSize: CGFloat = 24
        static let titleHeight: CGFloat = 18, valueHeight: CGFloat = 39
        static let legendHeight: CGFloat = 22, top: CGFloat = 12, legendGap: CGFloat = 10
        static let trackInset: CGFloat = 3, minimumScale = 0.72, arrowSize: CGFloat = 15
        static let trackSpace = Style.trackHeight + trackInset * 2
        static let unit = "项", times = "次", emptyOverdue = "暂无超期任务"
        static let extraHint = "不计入完成率", overview = "复盘", reflectHelp = "查看所选周的计划与实际用时"
        static let goals = "周目标", goalHelp = "查看各项目的每周投入目标、达成率和排期缺口"
        static let loadTitleLines = 1
        static let rateHelp = "仅统计计划内任务，临时完成单列。"
        static let delayHelp = "改到更晚日期才计延期，同一任务多次延期只显示一行。"
        static let runningHelp = "查看计划内正在进行的任务。", waitingHelp = "查看计划内还未开始的任务。"
        static let overdueHelp = "查看已过当前计划日的未完成任务，含临时任务。与截止日期分开判断。"
        static let extraHelp = "临时安排并已完成的任务，单独统计。"
        static let loadHelp = "负荷按每日容量设置计算。点击筛选已排期的全部未完成任务，含临时任务。"
        static let restore = "再次点击恢复全部", filter = "点击筛选任务", details = "查看明细"
        static let star = "star.fill", arrow = "chevron.right", close = "xmark.circle.fill"
    }
    @UIState private var showing: WeekPlanBreakdown?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Style.radius, style: .continuous)
        let overdue = WeekDashboardOverdue(rows: rows, today: today)
        let load = WeekDashboardLoad(start: start, capacities: dayCapacities)
        GeometryReader { proxy in
            if proxy.size.width >= Layout.minimumWidth {
                columns(width: proxy.size.width, overdue: overdue, load: load)
            } else {
                ScrollView(.horizontal) {
                    columns(width: Layout.scrollingWidth(for: proxy.size.width), overdue: overdue, load: load)
                }
            }
        }
        .frame(height: Layout.height)
        .background(Ink.sheet)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Style.divider, lineWidth: Style.hairline).allowsHitTesting(false) }
        .font(.system(size: Style.caption))
        .foregroundStyle(Style.secondary)
        .monospacedDigit()
        .onChange(of: start) { _, _ in showing = nil }
        .onChange(of: selection) { _, _ in showing = nil }
    }

    private func columns(width: CGFloat, overdue: WeekDashboardOverdue, load: WeekDashboardLoad) -> some View {
        let inset = width >= Layout.wide ? Layout.inset : Layout.narrowInset
        let middle = width * Layout.middleShare
        return HStack(alignment: .top, spacing: .zero) {
            planned
                .weekMetric(width: width * Layout.mainShare, inset: inset, top: Layout.top,
                            selected: selection == .finished || selection == .onTime || selection == .delayed)
            progress
                .weekMetric(width: middle, inset: inset, top: Layout.top,
                            selected: selection == .running || selection == .waiting)
                .weekDivider()
            issues(overdue)
                .weekMetric(width: middle, inset: inset, top: Layout.top,
                            selected: selection == .overdue || selection == .conflicts)
                .weekDivider()
            extras
                .weekMetric(width: middle, inset: inset, top: Layout.top, selected: selection == .extra)
                .weekDivider()
            capacity(load)
                .weekMetric(width: nil, inset: inset, top: Layout.top, selected: selection == .load)
                .weekDivider()
        }
        .frame(width: width, height: Layout.height)
    }

    private var planned: some View {
        VStack(alignment: .leading, spacing: .zero) {
            control(.finished, help: Layout.rateHelp + "取消 \(stats.cancelled) 项，来源未找到 \(stats.missing) 项。") {
                VStack(alignment: .leading, spacing: .zero) {
                    heading(.finished)
                    value(stats.total > .zero ? String(stats.finished) : PlanCalendarLayout.valueMissing,
                          suffix: stats.total > .zero ? "/ \(stats.total) 项" : nil,
                          rate: stats.total > .zero ? stats.rate : nil, size: Layout.mainSize)
                    WeekPlanTrack(fraction: stats.fraction).padding(.vertical, Layout.trackInset)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let confirmation, let active = PlanPolicy.calendar.dateInterval(of: .weekOfYear, for: today),
                   start == active.start || start == active.end {
                    WeekConfirmationButton(store: confirmation.store, start: start,
                                           omniEnabled: confirmation.omniEnabled, model: confirmation.model)
                        .id(start)
                }
            }
            HStack(spacing: Layout.legendGap) {
                timing(.onTime, count: stats.onTime, unit: Layout.unit,
                       help: "按原定日判断，晚完成 \(stats.late) 项，完成时间未知 \(stats.unknownTime) 项。")
                timing(.delayed, count: stats.delayed, unit: Layout.times, help: Layout.delayHelp)
            }
            .frame(height: Layout.legendHeight)
        }
    }

    private func timing(_ key: WeekPlanBreakdown, count: Int, unit: String, help: String) -> some View {
        HStack(spacing: .zero) {
            control(key, help: help) {
                HStack(spacing: MistLayout.compact) {
                    Text("\(key.rawValue) \(count) \(unit)")
                    selectedIcon(key)
                }
                .lineLimit(1).minimumScaleFactor(Layout.minimumScale)
                .frame(height: Layout.legendHeight)
            }
            detailButton(key) { arrow }
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: .zero) {
            control(.running, help: Layout.runningHelp) {
                VStack(alignment: .leading, spacing: .zero) {
                    heading(.running, dot: Style.running)
                    value(String(stats.running), suffix: Layout.unit)
                }
                .padding(.bottom, Layout.trackSpace)
            }
            control(.waiting, help: Layout.waitingHelp) {
                HStack(spacing: Style.gap) {
                    indicator(Style.waiting)
                    Text("\(WeekPlanBreakdown.waiting.rawValue) \(stats.waiting) 项")
                    selectedIcon(.waiting)
                }
                .lineLimit(1).minimumScaleFactor(Layout.minimumScale)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: Layout.legendHeight)
            }
        }
    }

    private func issues(_ overdue: WeekDashboardOverdue) -> some View {
        let longest = overdue.count == .zero ? Layout.emptyOverdue : "最长 \(overdue.longest) 天"
        let alert = conflicts.incomplete || conflicts.count > .zero
        return VStack(alignment: .leading, spacing: .zero) {
            control(.overdue, help: Layout.overdueHelp + longest) {
                VStack(alignment: .leading, spacing: .zero) {
                    heading(.overdue, dot: Style.overdue)
                    value(String(overdue.count), suffix: Layout.unit, rate: overdue.count > .zero ? longest : nil)
                }
                .padding(.bottom, Layout.trackSpace)
            }
            HStack(spacing: .zero) {
                control(.conflicts, help: conflicts.hint) {
                    HStack(spacing: MistLayout.compact) {
                        Text(conflicts.label)
                            .foregroundStyle(selection == .conflicts ? Style.running : (alert ? Style.amber : Style.secondary))
                        selectedIcon(.conflicts)
                    }
                    .lineLimit(1).minimumScaleFactor(Layout.minimumScale)
                    .frame(maxWidth: .infinity, alignment: .leading).frame(height: Layout.legendHeight)
                }
                detailButton(.conflicts) { arrow }
            }
        }
    }

    private var extras: some View {
        control(.extra, help: Layout.extraHelp) {
            VStack(alignment: .leading, spacing: .zero) {
                heading(.extra)
                value(String(stats.extras), suffix: Layout.unit)
                Text(stats.unplanned == .zero ? Layout.extraHint : "共 \(stats.unplanned) 项临时任务")
                    .lineLimit(1).minimumScaleFactor(Layout.minimumScale)
                    .foregroundStyle(Style.secondary)
                    .frame(height: Layout.legendHeight)
                    .padding(.top, Layout.trackSpace)
            }
        }
    }

    private func capacity(_ load: WeekDashboardLoad) -> some View {
        VStack(alignment: .leading, spacing: .zero) {
            HStack(spacing: Style.gap) {
                Button { select(.load) } label: { heading(.load) }.buttonStyle(.plain).help(Layout.loadHelp)
                if let showGoals {
                    Button(Layout.goals, action: showGoals)
                        .buttonStyle(.plain).foregroundStyle(Style.running)
                        .frame(height: Layout.titleHeight).help(Layout.goalHelp)
                }
                if let reflect {
                    Button(Layout.overview, action: reflect)
                        .buttonStyle(.plain).foregroundStyle(Style.running)
                        .frame(height: Layout.titleHeight).help(Layout.reflectHelp)
                }
            }.lineLimit(Layout.loadTitleLines).minimumScaleFactor(Layout.minimumScale)
            control(.load, help: Layout.loadHelp) {
                VStack(alignment: .leading, spacing: .zero) {
                    value(load.amount, suffix: load.capacityLabel, rate: load.rate)
                    WeekPlanTrack(fraction: load.fraction ?? .zero, background: Style.divider,
                                  tint: load.overloadedDays > .zero ? Style.overdue : Style.running)
                        .padding(.vertical, Layout.trackInset)
                }
            }
            detailButton(.load) {
                HStack(spacing: .zero) {
                    Text(load.note).lineLimit(1).minimumScaleFactor(Layout.minimumScale)
                        .foregroundStyle(load.overloadedDays > .zero ? Style.amber : Style.secondary)
                    Spacer(minLength: .zero)
                    arrow
                }
            }
        }
    }

    private func value(_ text: String, suffix: String?, rate: String? = nil,
                       size: CGFloat = Layout.middleSize) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: MistLayout.compact) {
            Text(text).font(.system(size: size, weight: .medium)).foregroundStyle(Ink.primary)
            if let suffix { Text(suffix).font(.callout) }
            if let rate {
                Spacer(minLength: .zero)
                Text(rate).font(.callout.weight(.medium)).foregroundStyle(Ink.primary)
            }
        }
        .lineLimit(1).minimumScaleFactor(Layout.minimumScale)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: Layout.valueHeight)
    }

    private func heading(_ key: WeekPlanBreakdown, dot: Color? = nil) -> some View {
        HStack(spacing: Style.gap) {
            if let dot { indicator(dot) }
            if key == .extra {
                Image(systemName: Layout.star).font(.caption2).foregroundStyle(Style.star)
            }
            Text(key.rawValue).font(.system(size: Layout.titleSize))
            selectedIcon(key)
        }
        .lineLimit(1).minimumScaleFactor(Layout.minimumScale)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: Layout.titleHeight)
    }

    private func indicator(_ color: Color) -> some View {
        Circle().fill(color).frame(width: Style.dot, height: Style.dot).accessibilityHidden(true)
    }

    @ViewBuilder private func selectedIcon(_ key: WeekPlanBreakdown) -> some View {
        if selection == key {
            Image(systemName: Layout.close).foregroundStyle(Style.running).accessibilityHidden(true)
        }
    }

    private var arrow: some View {
        Image(systemName: Layout.arrow).font(.caption2)
            .frame(width: Layout.arrowSize, height: Layout.legendHeight).accessibilityHidden(true)
    }

    private func select(_ key: WeekPlanBreakdown) {
        guard let onSelect else { showing = key; return }
        let reset = selection == key
        PlanArchivePolicy.log.debug("Week filter \(key.rawValue, privacy: .public), reset=\(reset)")
        showing = nil
        onSelect(reset ? nil : key)
    }

    private func control<Content: View>(_ key: WeekPlanBreakdown, help: String,
                                        @ViewBuilder label: () -> Content) -> some View {
        let action = onSelect == nil ? Layout.details : (selection == key ? Layout.restore : Layout.filter)
        return Button { select(key) } label: {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(selection == key ? Style.running : Style.secondary)
        .accessibilityAddTraits(selection == key ? .isSelected : [])
        .accessibilityHint(action)
        .help(help + action)
        .contextMenu { Button(Layout.details) { showing = key } }
        .popover(isPresented: presented(key)) {
            WeekDashboardDetails(key: key, rows: rows, today: today, stats: stats, hierarchy: hierarchy, runningIDs: runningIDs,
                                 conflicts: conflicts,
                                 load: WeekDashboardLoad(start: start, capacities: dayCapacities)) { item in
                showing = nil
                edit(item)
            }
        }
    }

    private func detailButton<Content: View>(_ key: WeekPlanBreakdown,
                                             @ViewBuilder label: () -> Content) -> some View {
        let hint = "查看\(key.rawValue)明细"
        return Button { showing = key } label: {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hint)
        .help(hint)
    }

    private func presented(_ key: WeekPlanBreakdown) -> Binding<Bool> {
        Binding(get: { showing == key }, set: { visible in
            if visible { showing = key } else if showing == key { showing = nil }
        })
    }
}

private extension View {
    func weekMetric(width: CGFloat?, inset: CGFloat, top: CGFloat, selected: Bool) -> some View {
        padding(.horizontal, inset)
            .padding(.top, top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .frame(width: width)
            .background(selected ? WeekPlanStyle.selected : .clear)
    }

    func weekDivider() -> some View {
        overlay(alignment: .leading) {
            Rectangle().fill(WeekPlanStyle.divider).frame(width: WeekPlanStyle.hairline).allowsHitTesting(false)
        }
    }
}
