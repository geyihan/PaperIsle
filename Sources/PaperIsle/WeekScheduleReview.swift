import SwiftUI

/// Editing here only changes the parent draft. The store still revalidates the
/// complete set, including rows hidden by the conflict filter.
struct WeekScheduleReview: View {
    private enum UI {
        static let title = "核对排期", task = "任务与项目", from = "原计划", to = "新计划", due = "截止日"
        static let status = "时间限制", remove = "移出", removeHelp = "移出本次调整，保留原计划"
        static let conflict = "时间受限", valid = "通过", only = "只看冲突"
        static let hint = "核对原时刻、延后与截止限制。仅修改本机计划。"
        static let change = "重新选择计划日", returnOriginal = "原计划"
        static let columns: CGFloat = 92, picker: CGFloat = 128, check: CGFloat = 94
        static let action: CGFloat = 52, height: CGFloat = 52, lines = 1
        static let warning = "exclamationmark.triangle", ok = "checkmark.circle"
        static func total(_ count: Int) -> String { "共 \(count) 项" }
        static func conflicts(_ count: Int) -> String { "\(count) 项冲突" }
    }

    let board: WeekSchedule
    let page: WeekSchedule.Preview
    let changes: [UUID: Date]
    let edit: (WeekSchedule.Row, Date?) -> Void
    @UIState private var onlyConflicts = false

    var body: some View {
        let filter = onlyConflicts && !page.conflicts.isEmpty
        let rows = filter ? page.changed.filter { page.conflicts.contains($0.id) } : page.changed
        VStack(spacing: .zero) {
            HStack(spacing: PlannerLayout.gap) {
                Text(UI.title).font(.headline)
                Text(UI.total(page.changed.count)).foregroundStyle(Ink.secondary)
                if !page.conflicts.isEmpty {
                    Label(UI.conflicts(page.conflicts.count), systemImage: UI.warning).foregroundStyle(.red)
                    Spacer()
                    Toggle(UI.only, isOn: $onlyConflicts).toggleStyle(.checkbox)
                } else {
                    Spacer()
                    Text(UI.hint).foregroundStyle(Ink.secondary)
                }
            }
            .font(.callout).padding(PlannerLayout.gap)
            Divider()
            HStack(spacing: MistLayout.gap) {
                Text(UI.task).frame(maxWidth: .infinity, alignment: .leading)
                Text(UI.from).frame(width: UI.columns)
                Text(UI.to).frame(width: UI.picker)
                Text(UI.due).frame(width: UI.columns)
                Text(UI.status).frame(width: UI.check)
                Color.clear.frame(width: UI.action, height: MistLayout.separator)
            }
            .font(.caption).foregroundStyle(Ink.secondary)
            .padding(.horizontal, PlannerLayout.gap).padding(.vertical, MistLayout.gap)
            .background(Ink.sidebar)
            Divider()
            ScrollView {
                LazyVStack(spacing: .zero) {
                    ForEach(rows) { row in
                        if let target = changes[row.id] {
                            entry(row, target: target)
                            Divider()
                        }
                    }
                }
            }
            .id(filter)
            .background(Ink.paper)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: page.conflicts.isEmpty) { _, empty in if empty { onlyConflicts = false } }
    }

    private func entry(_ row: WeekSchedule.Row, target: Date) -> some View {
        let late = page.conflicts.contains(row.id)
        let project = row.origin.label + PlanCalendarLayout.separator + (row.project?.fullName ?? PlanGroup.project.unassigned)
        return HStack(spacing: MistLayout.gap) {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: row.title).help(row.title)
                Text(verbatim: project).font(.caption).foregroundStyle(Ink.secondary)
                    .truncationMode(.middle).help(project)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(WeekPolicy.key(row.day)).frame(width: UI.columns)
            Menu {
                ForEach(board.days, id: \.self) { date in
                    let day = PlanCalendarLayout.weekday(date) + " " + WeekPolicy.key(date)
                    let suffix = row.day == date ? UI.returnOriginal : row.conflicts(on: date) ? UI.conflict : nil
                    Button(day + (suffix.map { PlanCalendarLayout.separator + $0 } ?? "")) { edit(row, date) }
                        .disabled(date == target)
                }
            } label: { Text(WeekPolicy.key(target)) }
            .frame(width: UI.picker).help(UI.change)
            .accessibilityLabel(UI.change + PlanCalendarLayout.separator + row.title)
            Text(row.due.map(WeekPolicy.key) ?? PlanCalendarLayout.valueMissing)
                .frame(width: UI.columns).foregroundStyle(late ? Color.red : Ink.secondary)
            Label(late ? UI.conflict : UI.valid, systemImage: late ? UI.warning : UI.ok)
                .foregroundStyle(late ? Color.red : Ink.accent).frame(width: UI.check)
            Button(UI.remove) { edit(row, nil) }
                .buttonStyle(.plain).foregroundStyle(Ink.accent).frame(width: UI.action)
                .help(UI.removeHelp).accessibilityLabel(UI.remove + PlanCalendarLayout.separator + row.title)
        }
        .font(.callout).monospacedDigit().lineLimit(UI.lines)
        .padding(.horizontal, PlannerLayout.gap).frame(height: UI.height)
    }
}
