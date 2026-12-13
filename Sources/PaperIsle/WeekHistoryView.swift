import SwiftUI
import IsleCore
import OSLog

struct WeekHistoryView: View {
    let start: Date
    let snapshots: [WeekSnapshot]
    let live: WeekSnapshot
    let select: (Date) -> Void
    let follow: (WeekHistory.Movement) -> Void

    private enum Layout {
        static let inset: CGFloat = 16, vertical: CGFloat = 12, gap: CGFloat = 10
        static let small: CGFloat = 5, rateAxis: CGFloat = 50, barWidth: CGFloat = 22
        static let corner: CGFloat = 6, rowHeight: CGFloat = 29, barHeight: CGFloat = 6
        static let numberWidth: CGFloat = 85, rateWidth: CGFloat = 58, nameWidth: CGFloat = 46
        static let sidebar: CGFloat = 0.34, scale: CGFloat = 0.78
        static let lineLimit = 1
        static let ratio = "任务构成", moves = "改期排行", completion = "完成情况"
        static let noTasks = "这段时间没有可统计的任务"
        static let noMoves = "没有改期记录"
        static let missing = "未保存快照", archived = "已归档", live = "未归档"
        static let explanation = "每项任务每周计一次，跳过已取消的记录。同一任务的累计改期次数取各周最大值。"
        static let inspect = "打开这项任务最近一次未取消的周记录，查看跟进情况"
        static func excluded(_ count: Int) -> String { "另有 \(count) 项已取消" }
        static let log = Logger(subsystem: Policy.subsystem, category: "week-history")
    }

    private enum Breakdown: String, CaseIterable {
        case projects = "项目", tags = "标签"
    }

    private struct Stamp: Equatable {
        let start: Date
        let captured: Date
        let count: Int

        init(_ snapshot: WeekSnapshot) {
            start = snapshot.start
            captured = snapshot.savedAt
            count = snapshot.entries.count
        }
    }

    private struct Request: Equatable {
        let start: Date
        let live: Stamp
        let weeks: [Stamp]
    }

    @UIState private var breakdown = Breakdown.projects
    @UIState private var result: WeekHistory?
    @UIState private var rendered: Request?
    @UIState private var issue: String?
    @UIState private var hovered: Date?

    init(start: Date, snapshots: [WeekSnapshot], live: WeekSnapshot, select: @escaping (Date) -> Void,
         follow: @escaping (WeekHistory.Movement) -> Void) {
        self.start = start
        self.snapshots = snapshots
        self.live = live
        self.select = select
        self.follow = follow
    }

    var body: some View {
        let input = Request(start: start, live: Stamp(live), weeks: snapshots.map(Stamp.init))
        Group {
            if rendered == input, let result {
                content(result)
            } else if rendered == input, let issue {
                Text(issue).foregroundStyle(Ink.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Ink.primary)
        .background(Ink.sheet)
        .task(id: input) { await load(input) }
    }

    private func load(_ input: Request) async {
        let job = Task.detached(priority: .userInitiated) { [start, snapshots, live] in
            try WeekHistory.make(start: start, snapshots: snapshots, live: live)
        }
        do {
            let history = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled else { return }
            result = history
            issue = nil
            rendered = input
            Layout.log.info("Weekly history prepared, weeks=\(history.points.count, privacy: .public), excluded cancellations=\(history.totals.cancelled, privacy: .public)")
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            result = nil
            issue = error.localizedDescription
            rendered = input
            Layout.log.error("Could not prepare weekly history")
        }
    }

    private func content(_ history: WeekHistory) -> some View {
        let saved = history.points.filter { $0.source == .archived }.count
        return VStack(alignment: .leading, spacing: Layout.gap) {
            HStack(spacing: Layout.gap) {
                Text("近 \(history.points.count) 周计划完成率").font(.headline)
                if history.points.last?.source == .live {
                    Text("选中周未归档").font(.callout).foregroundStyle(Ink.accent)
                }
                Spacer()
                Text("已归档 \(saved) 周 · 空白周无快照 · 点日期复盘").font(.callout).foregroundStyle(Ink.secondary)
            }
            HStack(alignment: .bottom, spacing: Layout.small) {
                ForEach(history.points) { point in week(point) }
            }
            Divider()
            GeometryReader { area in
                HStack(spacing: Layout.inset) {
                    summary(history).frame(width: area.size.width * Layout.sidebar)
                    Divider()
                    groups(history)
                }
            }
        }
        .padding(.horizontal, Layout.inset).padding(.vertical, Layout.vertical)
        .monospacedDigit()
    }

    private func week(_ point: WeekHistory.Point) -> some View {
        let calendar = PlanPolicy.calendar
        let label = "\(calendar.component(.month, from: point.start))/\(calendar.component(.day, from: point.start))"
        let state: String
        switch point.source {
        case .missing: state = Layout.missing
        case .live: state = Layout.live
        case .archived: state = Layout.archived
        }
        let detail = point.counts.total > .zero
            ? " · 计划内完成 \(point.counts.finished)/\(point.counts.total) 项 · \(point.counts.rate)"
            : (point.source == .missing ? "" : " · 无计划内任务")
        var description = "\(calendar.component(.year, from: point.start))/\(label) · \(state)\(detail)"
        if point.counts.cancelled > .zero {
            description += PlanCalendarLayout.separator + Layout.excluded(point.counts.cancelled)
        }
        let active = point.start == start
        return Button { select(point.start) } label: {
            VStack(spacing: Layout.small) {
                Text(point.source == .missing ? "" : point.counts.rate)
                    .font(.callout.weight(.medium))
                ZStack(alignment: .bottom) {
                    if point.counts.total > .zero {
                        RoundedRectangle(cornerRadius: Layout.small).fill(Ink.completionTrack)
                        RoundedRectangle(cornerRadius: Layout.small).fill(Ink.completion)
                            .frame(height: Layout.rateAxis * CGFloat(point.counts.fraction))
                    }
                }
                .frame(width: Layout.barWidth, height: Layout.rateAxis)
                Text(label).font(.caption.weight(active ? .semibold : .regular))
                    .foregroundStyle(active ? Ink.accent : Ink.secondary)
            }
            .padding(.vertical, Layout.small)
            .frame(minWidth: .zero, maxWidth: .infinity)
            .background(active ? Ink.selected : (hovered == point.start ? Ink.wash : .clear),
                        in: RoundedRectangle(cornerRadius: Layout.corner))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(description).accessibilityLabel(description)
        .accessibilityAddTraits(active ? .isSelected : [])
        .onHover { inside in
            if inside { hovered = point.start }
            else if hovered == point.start { hovered = nil }
        }
    }

    private func summary(_ history: WeekHistory) -> some View {
        let counts = history.totals
        return VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(Layout.ratio).font(.headline)
                Spacer()
                Text("按周累计 \(counts.occurrences) 项").font(.caption).foregroundStyle(Ink.secondary)
            }
            if let share = counts.plannedShare, let planned = counts.plannedPercent, let extra = counts.extraPercent {
                GeometryReader { area in
                    HStack(spacing: .zero) {
                        Ink.accent.frame(width: area.size.width * CGFloat(share))
                        PlanCalendarLayout.amber
                    }.clipShape(Capsule())
                }.frame(height: Layout.barHeight)
                HStack {
                    Text("计划内 \(counts.total) · \(planned)%").foregroundStyle(Ink.accent)
                    Spacer(minLength: Layout.small)
                    Text("临时 \(counts.unplanned) · \(extra)%").foregroundStyle(PlanCalendarLayout.amber)
                }.font(.callout).lineLimit(Layout.lineLimit).minimumScaleFactor(Layout.scale)
            } else {
                Text(Layout.noTasks).foregroundStyle(Ink.secondary).font(.callout)
            }
            if counts.cancelled > .zero {
                Text(Layout.excluded(counts.cancelled)).font(.caption).foregroundStyle(Ink.secondary)
            }
            Divider()
            HStack {
                Text(Layout.moves).font(.headline)
                Spacer()
                Text("同一任务取最大累计值").font(.caption).foregroundStyle(Ink.secondary)
            }.help(Layout.explanation)
            if history.movements.isEmpty {
                Text(Layout.noMoves).font(.callout).foregroundStyle(Ink.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: .zero) {
                        ForEach(history.movements) { task in
                            Button { follow(task) } label: {
                                HStack {
                                    Text(verbatim: task.title).lineLimit(Layout.lineLimit)
                                    Spacer(minLength: Layout.small)
                                    Text("\(task.count) 次").fixedSize().foregroundStyle(Ink.secondary)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(Ink.secondary)
                                }
                                .frame(height: Layout.rowHeight).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).accessibilityHint(Layout.inspect)
                            .help([task.title, WeekPolicy.key(task.latestWeek), Layout.inspect]
                                .joined(separator: PlanCalendarLayout.separator))
                        }
                    }
                }.id(start)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func groups(_ history: WeekHistory) -> some View {
        let rows = breakdown == .projects ? history.projects : history.tags
        return VStack(alignment: .leading, spacing: Layout.small) {
            HStack(spacing: Layout.gap) {
                Text(Layout.completion).font(.headline)
                Picker(Layout.completion, selection: $breakdown) {
                    ForEach(Breakdown.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
                Spacer(minLength: .zero)
                Text(breakdown == .projects ? "按周累计" : "按周累计 · 多标签分别计入")
                    .font(.caption).foregroundStyle(Ink.secondary)
            }
            columns(breakdown.rawValue, planned: "计划内完成", extra: "临时完成", rate: "计划完成率")
                .font(.caption).foregroundStyle(Ink.secondary)
            Divider()
            if rows.isEmpty {
                Text(Layout.noTasks).font(.callout).foregroundStyle(Ink.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: .zero) {
                        ForEach(rows) { group in
                            let counts = group.counts
                            columns(group.path, planned: completion(counts.finished, counts.total),
                                    extra: completion(counts.extras, counts.unplanned), rate: counts.rate)
                            .frame(height: Layout.rowHeight)
                        }
                    }
                }.id(breakdown).id(start)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func completion(_ done: Int, _ total: Int) -> String {
        total > .zero ? "\(done)/\(total)" : PlanCalendarLayout.valueMissing
    }

    private func columns(_ path: String, planned: String, extra: String, rate: String) -> some View {
        HStack(spacing: Layout.small) {
            Text(verbatim: path).truncationMode(.middle).help(path)
                .frame(minWidth: Layout.nameWidth, maxWidth: .infinity, alignment: .leading)
            Text(planned).frame(width: Layout.numberWidth, alignment: .trailing)
            Text(extra).frame(width: Layout.numberWidth, alignment: .trailing)
            Text(rate).frame(width: Layout.rateWidth, alignment: .trailing)
        }.lineLimit(Layout.lineLimit).minimumScaleFactor(Layout.scale)
    }
}
