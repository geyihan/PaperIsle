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
    static let taskConflicts = "按未完成任务计数，每项显示本周首次重叠，计入筛选外的已排任务。"
    static let calendarOff = "未启用 Apple 日历，仅检查任务。"
    static let calendarOn = "已核对所选日历的忙碌时段。"
    static let calendarPartial = "日历未完整核实，仅显示已知冲突。"
    static let unknown = "无法核实任务占用，冲突统计暂不可用。"
    static let unknownCount = "冲突未核实"
    static let noConflicts = "未发现时间冲突。"
}

extension WeekConflictSummary {
    var label: String {
        if incomplete {
            return count == .zero ? DashboardCopy.unknownCount : "冲突 \(count) · 未核实"
        }
        return "\(WeekPlanBreakdown.conflicts.rawValue) \(count) 项"
    }

    var hint: String {
        switch coverage {
        case .tasksOnly: DashboardCopy.taskConflicts + DashboardCopy.calendarOff
        case .complete: DashboardCopy.taskConflicts + DashboardCopy.calendarOn
        case .calendarIncomplete: DashboardCopy.taskConflicts + DashboardCopy.calendarPartial
        case .unavailable: DashboardCopy.unknown
        }
    }
}

private extension WeekConflictSummary.Hit {
    var detail: String {
        let calendar = PlanPolicy.calendar
        let exact = calendar.component(.second, from: interval.start) != .zero ||
            calendar.component(.second, from: interval.end) != .zero
        let start = interval.start.formatted(date: .omitted, time: exact ? .standard : .shortened)
        let end = interval.end.formatted(date: .omitted, time: exact ? .standard : .shortened)
        let day = PlanCalendarLayout.weekday(interval.start)
        let next = calendar.isDate(interval.start, inSameDayAs: interval.end)
            ? "" : PlanCalendarLayout.weekday(interval.end) + " "
        return "\(day) \(start)\(PlannerLayout.rangeSeparator)\(next)\(end)\(DashboardCopy.separator)\(source.rawValue)"
    }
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
    var hierarchy: PlannerListHierarchy = .empty
    var runningIDs: Set<UUID> = []
    var conflicts = WeekConflictSummary()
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
        let items = rows.filter { key.matches($0, today: today, runningIDs: runningIDs, conflicts: conflicts) }
        let title = key == .delayed ? "延期 \(stats.delayed) 次" : key.rawValue
        if key == .conflicts {
            Text(conflicts.label).font(.headline)
            Text(conflicts.hint).font(.callout)
                .foregroundStyle(conflicts.incomplete ? WeekPlanStyle.amber : Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("\(title) · \(items.count) 项").font(.headline)
        }
        if items.isEmpty {
            if key != .conflicts || !conflicts.incomplete {
                Text(key == .conflicts ? DashboardCopy.noConflicts : DashboardCopy.empty)
                    .font(.callout).foregroundStyle(Ink.secondary)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.gap) {
                    PlannerTaskRows(items, hierarchy: hierarchy, item: \.self) { item in taskRow(item) }
                }
            }
            .frame(maxHeight: Layout.height)
        }
    }

    private func taskRow(_ item: PlanItem) -> some View {
        Button { edit(item) } label: {
            HStack(alignment: .firstTextBaseline, spacing: WeekPlanStyle.gap) {
                if key != .conflicts, let day = item.planned {
                    Text(PlanCalendarLayout.weekday(day)).foregroundStyle(Ink.secondary)
                }
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    Text(verbatim: item.title).lineLimit(2).multilineTextAlignment(.leading)
                    if key == .conflicts, let hit = conflicts.first[item.id] {
                        Text(hit.detail).font(.callout).monospacedDigit()
                            .foregroundStyle(WeekPlanStyle.amber)
                    }
                }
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
