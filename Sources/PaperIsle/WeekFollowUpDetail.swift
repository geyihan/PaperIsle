import SwiftUI

struct WeekFollowUpDetail: View {
    let row: WeekFollowUp.Row
    let archived: Bool
    let blocked: Bool
    let edit: () -> Void
    let toggle: () -> Void

    private enum Layout {
        static let inset: CGFloat = 16, section: CGFloat = 14, gap: CGFloat = 10
        static let labelWidth: CGFloat = 78, dateWidth: CGFloat = 100, statusWidth: CGFloat = 68
        static let titleSize: CGFloat = 17, titleLines = 3, fieldLines = 2
        static let tagLimit = 6, tagSeparator = "、"
        static let saved = "快照", current = "现在", oldTitle = "快照标题"
        static let temporary = "临时工作", planned = "计划内"
        static let due = "截止时间", completed = "完成时间", reason = "最近改期原因"
        static let details = "任务详情…", finish = "标记完成", reopen = "重新打开"
        static let pending = "请先在下周排期中应用或撤回此任务的调整。"
        static let unavailable = "当前任务不可用。"
        static let external = "任务状态由 OmniFocus 管理。"
        static let cancelled = "可在任务详情中恢复已取消的任务。"
        static let markdown = "只更新本机进度，保留原文。"
        static let frozen = "更新当前任务，保留周快照。"
        static let timestamp = TaskPanelLayout.date.year()
    }

    var body: some View {
        VStack(spacing: .zero) {
            ScrollView {
                VStack(alignment: .leading, spacing: Layout.section) {
                    header
                    Divider()
                    VStack(alignment: .leading, spacing: Layout.gap) {
                        if archived {
                            progress(Layout.saved, date: row.date, status: row.entry.status,
                                     extra: row.entry.extra, historical: true)
                        }
                        if let current = row.current {
                            progress(Layout.current, date: current.planned, status: current.status,
                                     extra: current.extra, historical: false)
                        }
                    }
                    metadata
                }
                .padding(Layout.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(row.id)
            Divider()
            actions
        }
        .foregroundStyle(Ink.primary)
        .background(Ink.sheet)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack(alignment: .firstTextBaseline, spacing: Layout.gap) {
                let title = row.current?.title ?? row.entry.title
                Text(verbatim: title)
                    .font(.system(size: Layout.titleSize, weight: .semibold))
                    .lineLimit(Layout.titleLines).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled).help(title).accessibilityAddTraits(.isHeader)
                Spacer(minLength: .zero)
                Text(row.entry.origin.label).font(.callout).foregroundStyle(Ink.secondary).fixedSize()
            }
            if archived, let current = row.current, current.title != row.entry.title {
                field(Layout.oldTitle, row.entry.title)
            }
        }
    }

    private func progress(_ label: String, date: Date?, status: PlanStatus, extra: Bool,
                          historical: Bool) -> some View {
        HStack(spacing: Layout.gap) {
            caption(label)
            Text(date.map(WeekPolicy.key) ?? PlanScope.unscheduled.rawValue)
                .monospacedDigit()
                .foregroundStyle(!historical && row.moved ? Ink.accent : historical ? Ink.secondary : Ink.primary)
                .frame(width: Layout.dateWidth, alignment: .leading)
            Text(status.label)
                .foregroundStyle(historical ? Ink.secondary : statusColor(status))
                .frame(width: Layout.statusWidth, alignment: .leading)
            Text(extra ? Layout.temporary : Layout.planned)
                .foregroundStyle(extra ? PlanCalendarLayout.amber : Ink.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func statusColor(_ status: PlanStatus) -> Color {
        switch status {
        case .done: Ink.completion
        case .doing: Ink.accent
        case .todo: Ink.primary
        case .cancelled: Ink.secondary
        }
    }

    @ViewBuilder private var metadata: some View {
        // A task may have left its project. Only fall back to the saved project
        // when the live task itself is unavailable.
        let project = row.current == nil ? row.entry.project : row.current?.project
        let tags = row.current?.tags ?? row.entry.tags
        let latest = row.current?.moves.last { $0.from != nil }
        if project != nil || !tags.isEmpty || row.current?.due != nil || row.current?.completed != nil || latest != nil {
            Divider()
            VStack(alignment: .leading, spacing: Layout.gap) {
                if let project { field(PlanGroup.project.label, project.fullName) }
                if !tags.isEmpty {
                    let names = tags.prefix(Layout.tagLimit).map(\.name).joined(separator: Layout.tagSeparator)
                    let remaining = tags.count - Layout.tagLimit
                    field(PlanGroup.tag.label, remaining > .zero ? names + " +\(remaining)" : names)
                }
                if let due = row.current?.due { field(Layout.due, due.formatted(Layout.timestamp)) }
                if let completed = row.current?.completed {
                    field(Layout.completed, completed.formatted(Layout.timestamp))
                }
                if let latest { field(Layout.reason, latest.reason) }
            }
        }
    }

    private func caption(_ label: String) -> some View {
        Text(label).font(.callout).foregroundStyle(Ink.secondary)
            .frame(width: Layout.labelWidth, alignment: .leading)
    }

    private func field(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Layout.gap) {
            caption(label)
            Text(verbatim: value).lineLimit(Layout.fieldLines)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).help(value)
        }
    }

    private var hint: String? {
        guard let current = row.current else { return row.unavailableReason ?? Layout.unavailable }
        if blocked { return Layout.pending }
        if current.origin == .omniFocus { return Layout.external }
        if current.status == .cancelled { return Layout.cancelled }
        if current.origin == .markdown { return Layout.markdown }
        return archived ? Layout.frozen : nil
    }

    private var actions: some View {
        HStack(spacing: Layout.gap) {
            if let hint {
                Text(verbatim: hint).font(.callout)
                    .foregroundStyle(blocked ? PlanCalendarLayout.amber : Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: .zero)
            if let current = row.current {
                Button(Layout.details, action: edit).fixedSize().disabled(blocked || !row.canEdit)
                if row.canToggle {
                    Button(current.status == .done ? Layout.reopen : Layout.finish, action: toggle)
                        .themedPrimary().fixedSize().disabled(blocked)
                }
            }
        }
        .padding(.horizontal, Layout.inset).padding(.vertical, Layout.gap)
        .frame(minHeight: PaperLayout.barHeight)
    }
}
