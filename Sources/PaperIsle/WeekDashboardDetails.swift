import SwiftUI

private enum DashboardCopy {
    static let missingLoad = "暂无完整周容量"
    static let noTime = "净可用时间为零"
    static let daily = "查看每日负荷", count = "按件", countDays = "按件 · 每日明细"
    static let separator = " · ", arrow = "chevron.right"
    static let byTime = "未完成任务的已排用时 ÷ 每日净可用时间之和。分段按各段时长，其余按估时。未估时任务单列。"
    static let byCount = "每日未完成任务数之和 ÷ 每日上限之和。同一任务每天只计一项，未估时也计入。"
    static let scope = "按容量设置统计，有独立排期子任务的父任务不重复计入。"
    static let empty = "所选范围暂无此类任务。"
}

extension WeekDashboardLoad {
    var amount: String {
        guard !days.isEmpty, !lacksEstimates else { return PlanCalendarLayout.valueMissing }
        return byCount ? String(used) : PlanTimeModel.formatMinutes(used)
    }

    var capacityLabel: String? {
        guard !days.isEmpty else { return nil }
        return byCount ? "/ \(limit) 项" : "/ \(PlanTimeModel.formatMinutes(limit))"
    }

    var rate: String? {
        guard fraction != nil else { return nil }
        return PlanStats.rate(finished: used, total: limit)
    }

    var note: String {
        guard !days.isEmpty else { return DashboardCopy.missingLoad }
        var parts = [String]()
        if byCount { parts.append(DashboardCopy.count) }
        if !byCount && unestimated > .zero { parts.append("\(unestimated) 项未估时") }
        if overloadedDays > .zero { parts.append("\(overloadedDays) 天超载") }
        if !byCount && limit == .zero && parts.isEmpty { return DashboardCopy.noTime }
        if byCount && overloadedDays == .zero { return DashboardCopy.countDays }
        return parts.isEmpty ? DashboardCopy.daily : parts.joined(separator: DashboardCopy.separator)
    }
}

struct WeekDashboardDetails: View {
    let key: WeekPlanBreakdown
    let rows: [PlanItem]
    let today: Date
    let stats: PlanStats
    var runningIDs: Set<UUID> = []
    let load: WeekDashboardLoad
    let edit: (PlanItem) -> Void

    private enum Layout {
        static let width: CGFloat = 320, loadWidth: CGFloat = 384
        static let height: CGFloat = 280, gap: CGFloat = 10, inset: CGFloat = 16
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            if key == .load {
                capacity
            } else {
                tasks
            }
        }
        .padding(Layout.inset).frame(width: key == .load ? Layout.loadWidth : Layout.width, alignment: .leading)
        .font(.body).foregroundStyle(Ink.primary)
    }

    @ViewBuilder private var capacity: some View {
        Text(key.rawValue).font(.headline)
        if load.days.isEmpty {
            Text(DashboardCopy.missingLoad).foregroundStyle(Ink.secondary)
        } else {
            Text((load.byCount ? DashboardCopy.byCount : DashboardCopy.byTime) + DashboardCopy.scope)
                .font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(load.days) { day in
                HStack(alignment: .firstTextBaseline, spacing: Layout.gap) {
                    Text(PlanCalendarLayout.weekday(day.date)).fixedSize()
                    Text(day.tooltip)
                        .font(.callout).foregroundStyle(day.isOverloaded ? WeekPlanStyle.amber : Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var tasks: some View {
        let items = rows.filter { key.matches($0, today: today, runningIDs: runningIDs) }
        let title = key == .delayed ? "延期 \(stats.delayed) 次" : key.rawValue
        Text("\(title) · \(items.count) 项").font(.headline)
        if items.isEmpty {
            Text(DashboardCopy.empty).font(.callout).foregroundStyle(Ink.secondary)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.gap) {
                    ForEach(items) { item in
                        Button { edit(item) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: WeekPlanStyle.gap) {
                                if let day = item.planned {
                                    Text(PlanCalendarLayout.weekday(day)).foregroundStyle(Ink.secondary)
                                }
                                Text(verbatim: item.title).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer(minLength: .zero)
                                if key == .delayed {
                                    Text("\(PlanStats([item]).delayed) 次").foregroundStyle(Ink.secondary)
                                }
                                Image(systemName: DashboardCopy.arrow).font(.caption).foregroundStyle(Ink.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(item.title)
                    }
                }
            }
            .frame(maxHeight: Layout.height)
        }
    }
}
