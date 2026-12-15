import SwiftUI

private enum ScopeImpactUI {
    typealias Impact = PlanWorkScope.Impact
    static let line = 1, detail = "影响明细", thisWeek = "本周", nextWeek = "下周"
    static let weekHint = "按当周有排期或实际完成的任务去重，包含临时工作。"
    static let chartHint = "按当前时段、来源、客户、项目、分组和显示设置比较可见行，折叠的任务不计入。"
    static let unavailable = "筛选失效", empty = "没有任务或项目行变化"
    static let filter = "当前筛选联动", stale = "原范围失效"
    static let project = "按项目 ID 排除", inclusion = "不在纳入文件夹内"
    static let folder = "排除文件夹", previous = "原规则"
    static let spacing: CGFloat = 24
    static func delta(_ label: String, _ delta: Impact.Delta) -> String {
        "\(label)   隐藏 \(delta.hidden) 项  ·  恢复 \(delta.restored) 项"
    }
    static func counts(_ value: Impact.Chart.Counts) -> String {
        value.unavailable ? unavailable : "\(value.projects) 个分组  ·  \(value.tasks) 个任务行"
    }
    static func comparison(_ chart: Impact.Chart) -> String {
        "\(counts(chart.before))   →   \(counts(chart.after))"
    }
    static func cause(_ group: Impact.Group) -> String {
        let reason = switch group.cause {
        case .unavailable: stale
        case .filter: filter
        case .inclusion: inclusion
        case .project: project + GanttUI.separator + group.id
        case .folder(let choice): folder + GanttUI.separator + choice.title + GanttUI.separator + choice.id
        }
        return group.direction == .restore ? previous + GanttUI.separator + reason : reason
    }
}

struct ScopeImpactView<Rules: View>: View {
    private typealias Impact = PlanWorkScope.Impact
    private enum Tab: String {
        case rules = "规则变更", all = "全部时段", chart = "当前甘特图"
        func count(_ n: Int) -> String { "\(rawValue)  \(n)" }
    }
    private typealias UI = ScopeImpactUI

    private let impact: Impact
    private let ruleCount: Int
    private let rules: Rules
    @UIState private var tab: Tab

    init(impact: PlanWorkScope.Impact, ruleCount: Int, showChart: Bool, @ViewBuilder rules: () -> Rules) {
        self.impact = impact
        self.ruleCount = ruleCount
        self.rules = rules()
        _tab = UIState(initialValue: showChart && impact.chart != nil ? .chart : .rules)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                HStack(spacing: UI.spacing) {
                    Text(UI.delta(UI.thisWeek, impact.current))
                    Text(UI.delta(UI.nextWeek, impact.next))
                }.help(UI.weekHint)
                if let chart = impact.chart {
                    HStack {
                        Text(Tab.chart.rawValue).fontWeight(.medium)
                        Text(chart.title).foregroundStyle(Ink.secondary)
                        Spacer()
                        Text(UI.comparison(chart)).foregroundStyle(chart.after.unavailable ? Ink.accent : Ink.primary)
                    }.help(UI.chartHint)
                }
                Picker(UI.detail, selection: $tab) {
                    Text(Tab.rules.count(ruleCount)).tag(Tab.rules)
                    Text(Tab.all.count(impact.total.total)).tag(Tab.all)
                    if impact.chart != nil { Text(Tab.chart.rawValue).tag(Tab.chart) }
                }.labelsHidden().pickerStyle(.segmented)
            }
            .font(.callout).monospacedDigit().lineLimit(UI.line)
            .padding(.horizontal, PlannerLayout.margin).padding(.vertical, PlannerLayout.gap)
            Divider()
            switch tab {
            case .rules: rules
            case .all: list(impact.groups)
            case .chart: list(impact.chart?.groups ?? [])
            }
        }
    }

    @ViewBuilder private func list(_ groups: [Impact.Group]) -> some View {
        if groups.isEmpty {
            Text(UI.empty).foregroundStyle(Ink.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    ForEach(groups) { group in
                        header(group)
                        ForEach(group.entries) { entry in
                            HStack(spacing: MistLayout.interval) {
                                label(entry.direction)
                                Text(verbatim: entry.title).help(entry.title)
                                Spacer()
                                Text(entry.origin.label).foregroundStyle(Ink.secondary)
                            }.padding(.leading, PlannerLayout.margin)
                        }
                        Divider()
                    }
                }.lineLimit(UI.line).padding(.horizontal, PlannerLayout.margin).padding(.vertical, PlannerLayout.gap)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper)
        }
    }

    private func header(_ group: Impact.Group) -> some View {
        let reason = UI.cause(group)
        return HStack(spacing: MistLayout.interval) {
            if let direction = group.direction { label(direction) }
            Text(verbatim: group.title).fontWeight(.medium).truncationMode(.middle)
                .help(group.title + GanttUI.separator + group.id)
            Spacer()
            Text(verbatim: reason).font(.callout).foregroundStyle(Ink.secondary).truncationMode(.middle).help(reason)
        }.padding(.vertical, MistLayout.compact)
    }

    private func label(_ direction: Impact.Direction) -> some View {
        Text(direction.rawValue).font(.callout).foregroundStyle(direction == .restore ? Ink.accent : Ink.secondary)
            .fixedSize()
    }
}
