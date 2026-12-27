import SwiftUI
import IsleCore
import OSLog

struct DossierHistoryPanel: View {
    private typealias Snapshot = DossierHistorySnapshot

    private enum UI {
        static let preview = "当前快照预览", record = "记录当前快照…"
        static let confirm = "将当前快照保存在本机？", save = "确认记录", cancel = "取消"
        static let local = "仅在本机保存时间、统计和用于对照的指纹。不会修改任务或创建结案笔记。"
        static let unchanged = "与最近一次记录相同，无需重复保存。"
        static let history = "快照对照", empty = "还没有已确认的快照。首次记录后才能对照，不补录此前的项目进度。"
        static let single = "当前仅有一份记录，暂无可对照的变化。"
        static let truncated = "更早的快照已超出本机保留范围。"
        static let unavailable = "所选快照无法核对，请重新打开项目档案。"
        static let earlier = "较早", later = "较晚", metric = "末级任务", change = "净变化"
        static let total = "总数", completed = "有完成日期", undated = "完成时间待核"
        static let pending = "未完成", overdue = "其中逾期", milestones = "里程碑", moves = "排期记录"
        static let membership = "末级任务成员或来源已变化，两次统计包含的任务可能不同。"
        static let changed = "快照核对的项目或任务字段有变化。"
        static let equal = "快照核对的项目和任务字段未见变化。"
        static let boundary = "对照范围不含资料正文和实际工时。净变化只比较两次观察值，无法推算期间完成了几项任务或发生了几次改期。"
        static let acceptedLog = "Confirmed local project snapshot preview"
        static let rejectedLog = "Discarded stale project snapshot preview"
        static let firstOrdinal = 1

        static func date(_ date: Date) -> String { date.formatted(date: .numeric, time: .standard) }
        static func times(_ value: Snapshot) -> String {
            "观察于 \(date(value.date)) · 最近同步 \(date(value.synced))"
        }
        static func summary(_ value: Snapshot) -> String {
            "末级任务 \(value.total) 项，\(completed) \(value.completed) 项，\(undated) \(value.undated) 项，" +
                "\(pending) \(value.pending) 项（\(overdue) \(value.overdue) 项）。" +
                "\(milestones) \(value.milestones) 项，现存\(moves) \(value.moves) 条（含首次排期、重新排期和日期待核记录）。"
        }
        static func coverage(_ count: Int, _ start: Date) -> String {
            "本机已保留 \(count)/\(DossierHistoryPolicy.maxSnapshots) 份，最早记录于 \(date(start))。"
        }
        static func removal(_ oldest: Snapshot) -> String {
            "已达保留上限，保存后将移除 \(date(oldest.date)) 的最早一份快照。"
        }
        static func choice(_ date: Date, position: Int?) -> String {
            let label = position.map { "第 \($0 + firstOrdinal) 份" } ?? preview
            return label + PlanReport.Format.separator + self.date(date)
        }
        static func signed(_ value: Int) -> String { value > .zero ? "+\(value)" : String(value) }
    }

    let history: ProjectDossierHistory
    let saveSnapshot: () -> Void
    @Environment(\.isEnabled) private var enabled
    @UIState private var pending: Snapshot?
    @UIState private var start: Date?
    @UIState private var end: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(UI.preview).font(.headline).accessibilityAddTraits(.isHeader)
            Text(UI.times(history.current)).font(.caption).foregroundStyle(.secondary)
            Text(UI.summary(history.current))
            if history.canConfirm {
                if let oldest = expiring { Text(UI.removal(oldest)).font(.callout) }
                Button(UI.record) { pending = history.current }.themedPrimary()
            } else if history.atCapacity {
                Text(DossierHistoryPolicy.full.message).font(.callout)
            } else {
                Text(UI.unchanged).foregroundStyle(.secondary)
            }
            Divider()
            Text(UI.history).font(.headline).accessibilityAddTraits(.isHeader)
            if let start = history.coverageStart {
                Text(UI.coverage(history.snapshots.count, start)).font(.caption).foregroundStyle(.secondary)
                if history.truncated { Text(UI.truncated).font(.callout) }
                comparison
            } else {
                Text(UI.empty).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: history.current) { _, _ in reset() }
        .onChange(of: history.snapshots) { _, _ in reset() }
        .alert(UI.confirm, isPresented: Binding(get: { pending != nil },
            set: { if !$0 { pending = nil } }), presenting: pending) { snapshot in
            Button(UI.cancel, role: .cancel) {}
            Button(UI.save) {
                guard enabled, history.canConfirm, history.current == snapshot else {
                    ReportPolicy.log.warning("\(UI.rejectedLog, privacy: .public)")
                    return
                }
                ReportPolicy.log.info("\(UI.acceptedLog, privacy: .public)")
                saveSnapshot()
            }
        } message: { snapshot in
            Text(verbatim: [UI.times(snapshot), UI.summary(snapshot), UI.local, expiring.map(UI.removal)]
                .compactMap { $0 }.joined(separator: PlanReport.Format.paragraph))
        }
    }

    private var expiring: Snapshot? {
        history.snapshots.count == DossierHistoryPolicy.maxSnapshots ? history.snapshots.first : nil
    }

    private func reset() {
        pending = nil
        start = nil
        end = nil
    }

    // Only archived observations can start an interval. The unsaved preview
    // is a separate endpoint, even when its figures match the latest record.
    @ViewBuilder private var comparison: some View {
        let saved = history.snapshots
        let canAppend = saved.last.map { $0.date < history.current.date } == true
        let ends = (canAppend ? saved + [history.current] : saved).dropFirst()
        if let after = ends.first(where: { $0.date == end }) ?? ends.last {
            let earlier = saved.prefix(while: { $0.date < after.date })
            if let before = earlier.first(where: { $0.date == start }) ?? earlier.last {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: MistLayout.interval) { choices(earlier, before, ends, after) }
                    VStack(alignment: .leading, spacing: MistLayout.gap) { choices(earlier, before, ends, after) }
                }
                if let diff = try? history.difference(from: before, to: after) {
                    metrics(diff)
                    if diff.membersChanged { Text(UI.membership).font(.callout) }
                    Text(diff.contentChanged ? UI.changed : UI.equal).font(.callout)
                    Text(UI.boundary).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(UI.unavailable).foregroundStyle(.secondary)
                }
            }
        } else {
            Text(UI.single).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func choices(_ earlier: ArraySlice<Snapshot>, _ before: Snapshot,
                                      _ later: ArraySlice<Snapshot>, _ after: Snapshot) -> some View {
        picker(UI.earlier, earlier, Binding(get: { before.date }, set: { start = $0 }))
        picker(UI.later, later, Binding(get: { after.date }, set: { date in
            end = date
            if let start, start >= date { self.start = nil }
        }))
    }

    private func picker(_ label: String, _ options: ArraySlice<Snapshot>, _ selection: Binding<Date>) -> some View {
        Picker(label, selection: selection) {
            ForEach(options) { snapshot in
                let index = history.snapshots.firstIndex { $0.date == snapshot.date }
                Text(UI.choice(snapshot.date, position: index)).tag(snapshot.date)
            }
        }
        .pickerStyle(.menu)
    }

    private func metrics(_ diff: DossierHistoryDiff) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: MistLayout.interval, verticalSpacing: MistLayout.gap) {
            GridRow {
                Text(UI.metric).gridColumnAlignment(.leading)
                Text(UI.earlier).frame(maxWidth: .infinity, alignment: .trailing)
                Text(UI.later).frame(maxWidth: .infinity, alignment: .trailing)
                Text(UI.change).frame(maxWidth: .infinity, alignment: .trailing)
            }.foregroundStyle(.secondary)
            Divider()
            row(UI.total, diff.before.total, diff.after.total, diff.total)
            row(UI.completed, diff.before.completed, diff.after.completed, diff.completed)
            row(UI.undated, diff.before.undated, diff.after.undated, diff.undated)
            row(UI.pending, diff.before.pending, diff.after.pending, diff.pending)
            row(UI.overdue, diff.before.overdue, diff.after.overdue, diff.overdue)
            row(UI.milestones, diff.before.milestones, diff.after.milestones, diff.milestones)
            row(UI.moves, diff.before.moves, diff.after.moves, diff.moves)
        }
        .monospacedDigit()
    }

    private func row(_ name: String, _ before: Int, _ after: Int, _ net: Int) -> some View {
        GridRow {
            Text(name)
            Text(String(before)).accessibilityLabel(UI.earlier).accessibilityValue(String(before))
            Text(String(after)).accessibilityLabel(UI.later).accessibilityValue(String(after))
            Text(UI.signed(net)).fontWeight(net == .zero ? .regular : .semibold)
                .accessibilityLabel(UI.change).accessibilityValue(UI.signed(net))
        }
    }
}
