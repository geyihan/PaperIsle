import SwiftUI

/// All tabs use the same authorized task set. The only task action is a
/// request to inspect a live execution, never a change to the archived plan.
struct WeekVariancePanel: View {
    private typealias Style = WeekPlanStyle
    private typealias Copy = WeekVariance.Copy
    enum Section: String, CaseIterable, Identifiable {
        case effort = "本周投入", estimates = "整项估时", trends = "项目与趋势"
        var id: Self { self }
    }
    private enum Span: Int, CaseIterable, Identifiable {
        case short = 4, long = 12
        var id: Self { self }
    }
    private enum UI {
        static let picker = "复盘内容", duration = "统计周期"
        static let expand = "chevron.down", collapse = "chevron.up"
        static func findings(_ count: Int) -> String { "复盘发现 \(count)" }
        static let detail = "查看任务", actual = "本周投入", result = "本周结果"
        static let estimate = "整项估时", spent = "累计实耗", delta = "估时偏差"
        static let pageSize = 8, titleLines = 2, step = 1
        static let back = "上一页", next = "下一页"
        static let metricHeight: CGFloat = 42, columnWidth: CGFloat = 105, spanWidth: CGFloat = 128
        static let projects = "项目投入", trend = "每周对照"
        static let goals = "项目每周投入目标"
        static let goalScope = "按当前目标和筛选范围重算，达成率只计实际投入。"
        static let week = "周一", project = "项目", completion = "完成"
        static let recorded = "记录投入", saved = "原排时长", unknown = "不可比"
        static let archived = "整项估时优先用首次留存值。带 * 的任务使用当前估时。"
        static let hint = "投入含计划外任务。带 * 表示部分记录缺失。周未结束、缺原计划或记录不全时，暂不计算差额。"
        static let confirmed = "确认时安排"
        static let current = "当前已排", marked = " *", ongoing = "截至当前", gap = "投入差额"
        static func progress(_ finished: Int, _ planned: Int) -> String {
            planned == .zero ? Copy.notApplicable : "\(finished) / \(planned)"
        }
        static func partCount(_ count: Int) -> String { "\(count) 段 · " }
        static func points(_ count: Int) -> String { "近 \(count) 周" }
        static func page(_ offset: Int, _ count: Int) -> String {
            "\(offset + step)–\(min(offset + pageSize, count)) / \(count)"
        }
    }

    let report: WeekReflection
    let warning: String?
    let open: (UUID) -> Void
    @UIState var section: Section = .effort
    @UIState private var span = Span.short
    @UIState private var offset = Int.zero
    @UIState private var expanded = false
    private var value: WeekVariance { report.analysis }

    var body: some View {
        let findings = value.findings
        VStack(alignment: .leading, spacing: Style.dayInset) {
            HStack {
                Text(report.dates)
                if value.ongoing { Text(UI.ongoing) }
                Spacer()
                Text(report.scope)
            }.font(.callout).foregroundStyle(Ink.secondary)
            HStack(spacing: Style.dayTop) {
                metric(value.basis + UI.completion, UI.progress(value.finished, value.planned))
                Divider().frame(height: UI.metricHeight)
                metric(value.isConfirmed ? UI.confirmed : (value.hasBaseline ? UI.saved : UI.current), value.knownMinutes)
                Divider().frame(height: UI.metricHeight)
                metric(UI.recorded, Copy.effort(value.seconds))
            }
            .padding(Style.dayInset)
            .background(Ink.paper, in: RoundedRectangle(cornerRadius: Style.radius))
            HStack {
                Text(warning ?? value.stamp)
                    .help(value.initialCapture.map { Copy.baseline($0, zone: value.zone) } ?? value.stamp)
                Spacer()
                if value.outside > .zero { Text(value.outsideText) }
            }.font(.callout).foregroundStyle(warning == nil ? Ink.secondary : Style.amber)
            if !value.changeText.isEmpty { hint(value.changeText) }
            HStack {
                Picker(UI.picker, selection: $section) {
                    ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .onChange(of: section) { _, _ in offset = .zero; expanded = false }
                Spacer()
                if !findings.isEmpty {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack {
                            Text(UI.findings(findings.count))
                            Image(systemName: expanded ? UI.collapse : UI.expand)
                        }
                    }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Style.dayInset) {
                    if expanded { discoveries(findings) }
                    switch section {
                    case .effort:
                        if let gap = value.gapText { hint(gap) }
                        if !value.rows.isEmpty || value.progress.isEmpty {
                            table(value.rows, estimates: false)
                            hint(Copy.effortNote)
                        }
                        WeekReflectionProgressList(groups: value.progress)
                    case .estimates:
                        HStack {
                            Text(value.differenceText).fontWeight(.medium)
                            Spacer()
                            hint(value.coverageText)
                        }
                        table(value.estimates, estimates: true)
                        hint(Copy.estimateNote + UI.archived)
                    case .trends: trends
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, Style.gap)
            }.id(section).id(expanded)
        }
        .monospacedDigit()
        .padding(Style.dayTop)
    }

    private func discoveries(_ findings: [WeekVariance.Finding]) -> some View {
        VStack(alignment: .leading, spacing: Style.dayInset) {
            ForEach(findings) { finding in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: Style.gap) {
                        Text(finding.title).fontWeight(.medium)
                        hint(finding.evidence)
                    }
                    Spacer()
                    if let id = finding.task, value.rows.contains(where: { $0.id == id && $0.canOpen }) {
                        Button(UI.detail) { open(id) }.fixedSize()
                    }
                }
            }
            Divider()
        }
    }

    private func metric(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: Style.gap) {
            Text(label).font(.callout).foregroundStyle(Ink.secondary)
            Text(text).font(.title2.weight(.semibold))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func table(_ rows: [WeekVariance.Row], estimates: Bool) -> some View {
        let start = offset < rows.count ? offset : .zero
        let list = rows.dropFirst(start).prefix(UI.pageSize).map { row -> WeekVarianceList.Row in
            let part = row.original?.parts.count ?? .zero
            let planned = row.original.map { entry in
                let duration = entry.container || entry.milestone ? Copy.notApplicable : Copy.time(entry.minutes)
                return (part > .zero ? UI.partCount(part) : "") + duration
            } ?? Copy.notApplicable
            let mark = row.estimatedAtCapture || row.estimate == nil ? "" : UI.marked
            let result = estimates ? row.delta.map(WeekReflection.Copy.delta) ?? UI.unknown : Copy.status(row)
            let warm = estimates ? (row.delta ?? .zero) > .zero : row.outcome == .moved
            return .init(id: row.id, title: row.title, planned: estimates ? Copy.time(row.estimate) + mark : planned,
                         actual: Copy.effort(estimates ? row.cumulative : row.seconds), result: result,
                         tone: warm ? .warm : .normal, canOpen: row.canOpen)
        }
        return VStack(spacing: Style.gap) {
            WeekVarianceList(rows: list, plannedTitle: estimates ? UI.estimate : value.basis,
                             actualTitle: estimates ? UI.spent : UI.actual,
                             resultTitle: estimates ? UI.delta : UI.result, open: open)
            pagination(rows.count, start: start)
        }
    }

    @ViewBuilder private func pagination(_ count: Int, start: Int) -> some View {
        if count > UI.pageSize {
            HStack {
                hint(UI.page(start, count))
                Spacer()
                Button(UI.back) { offset = max(.zero, start - UI.pageSize) }.disabled(start == .zero)
                Button(UI.next) { offset = start + UI.pageSize }.disabled(start + UI.pageSize >= count)
            }
        }
    }

    private func line(_ name: String, _ plan: String, _ actual: String, _ progress: String) -> some View {
        HStack {
            Text(name).lineLimit(UI.titleLines).help(name)
            Spacer()
            Text(plan).frame(width: UI.columnWidth, alignment: .trailing)
            Text(actual).frame(width: UI.columnWidth, alignment: .trailing)
            Text(progress).frame(width: UI.columnWidth, alignment: .trailing)
        }
    }

    @ViewBuilder private var trends: some View {
        let start = offset < value.projects.count ? offset : .zero
        if !value.weeklyGoals.isEmpty {
            Text(UI.goals).font(.headline)
            hint(UI.goalScope)
            ProjectWeeklyGoalRows(rows: value.weeklyGoals)
            Divider()
        }
        Text(UI.projects).font(.headline)
        line(UI.project, value.basis, UI.recorded, UI.completion).foregroundStyle(Ink.secondary)
        ForEach(value.projects.dropFirst(start).prefix(UI.pageSize)) { project in
            let minutes = project.minutes > .zero ? Copy.time(project.minutes) : Copy.notApplicable
            line(project.name, minutes + (project.missing > .zero ? UI.marked : ""),
                 Copy.effort(project.seconds), UI.progress(project.finished, project.planned))
        }
        pagination(value.projects.count, start: start)
        Divider()
        HStack {
            Text(UI.trend).font(.headline)
            Spacer()
            Picker(UI.duration, selection: $span) {
                ForEach(Span.allCases) { Text(UI.points($0.rawValue)).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().frame(width: UI.spanWidth)
        }
        line(UI.week, UI.saved, UI.recorded, UI.gap).foregroundStyle(Ink.secondary)
        ForEach(value.trend.suffix(span.rawValue).reversed()) { point in
            let minutes = point.minutes.map(PlanTimeModel.formatMinutes) ?? Copy.notApplicable
            let delta = point.delta.map(WeekReflection.Copy.delta)
            line(WeekPolicy.key(point.start), minutes + (point.missing > .zero ? UI.marked : ""),
                 Copy.effort(point.seconds) + (point.unlogged > .zero ? UI.marked : ""), delta ?? Copy.notApplicable)
        }
        hint(UI.hint)
    }
}
