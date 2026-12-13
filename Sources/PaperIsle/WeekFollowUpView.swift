import SwiftUI
import OSLog
import IsleCore

/// Lives in WeekCenter so changing tabs or writing to the store does not
/// reset the chosen filter, query or task.
struct WeekFollowSelection {
    var filter = WeekFollowUp.Filter.open
    var query = ""
    var id: UUID?

    static func showing(_ id: UUID) -> Self { Self(filter: .all, id: id) }
}

struct WeekFollowUpView: View {
    typealias Row = WeekFollowUp.Row
    let week: WeekSnapshot
    let archived: Bool
    let items: [PlanItem]
    let version: UUID
    let draft: WeekScheduleDraft
    @Binding var choice: WeekFollowSelection
    let edit: (Row) -> Void
    let toggle: (Row) -> Void

    private enum Layout {
        static let sidebar: CGFloat = 348, tools: CGFloat = 48, search: CGFloat = 244
        static let inset: CGFloat = 14, gap: CGFloat = 9, small: CGFloat = 4
        static let height: CGFloat = 52, filterHeight: CGFloat = 26
        static let searchPrompt = "搜索原名、现名、项目或标签"
        static let clear = "清除跟进搜索"
        static let noResults = "没有匹配的任务"
        static let noTasks = "这一周没有任务"
        static let noOpen = "这一周已没有待跟进任务"
        static let showAll = "查看全部任务"
        static let changed = "已改至 "
        static let renamed = "已更名"
        static let unplanned = "未排期"
        static let pending = "排期草稿"
        static let failed = "跟进列表载入失败"
        static let detail = "按当前状态筛选，数字为所选周中各状态的任务总数。"
        static let log = Logger(subsystem: Policy.subsystem, category: "week-follow-up")
    }

    private struct Request: Equatable, Sendable {
        let version: UUID
        let start: Date
        let query: String
        let filter: WeekFollowUp.Filter
    }

    @UIState private var rendered: Request?
    @UIState private var index: WeekFollowUp?
    @UIState private var rows = [Row]()
    @UIState private var issue: String?
    @UIState private var hovered: UUID?

    private var request: Request {
        Request(version: version, start: week.start, query: choice.query, filter: choice.filter)
    }

    var body: some View {
        let input = request
        VStack(spacing: .zero) {
            controls
            Divider()
            Group {
                if rendered != input {
                    ProgressView().controlSize(.small)
                } else if let issue {
                    BlankState(symbol: "exclamationmark.circle", title: Layout.failed, detail: issue)
                } else if rows.isEmpty {
                    empty
                } else {
                    HStack(spacing: .zero) {
                        results.frame(width: Layout.sidebar)
                        Divider()
                        if let selected = choice.id.flatMap({ id in rows.first { $0.id == id } }) ?? rows.first {
                            WeekFollowUpDetail(row: selected, archived: archived,
                                               blocked: selected.current.map { draft.contains($0.id) } ?? false,
                                               edit: { edit(selected) }, toggle: { toggle(selected) })
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(Ink.primary).background(Ink.sheet)
        .task(id: input) { await load(input) }
    }

    private var controls: some View {
        HStack(spacing: Layout.gap) {
            HStack(spacing: Layout.small) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.secondary)
                TextField(Layout.searchPrompt, text: $choice.query)
                    .textFieldStyle(.plain).accessibilityLabel(Layout.searchPrompt)
                if !choice.query.isEmpty {
                    IconButton("xmark.circle.fill", Layout.clear) { choice.query = "" }
                }
            }
            .padding(.leading, Layout.gap)
            .frame(width: Layout.search, height: PlannerLayout.stripHeight)
            .overlay {
                RoundedRectangle(cornerRadius: ControlLayout.radius)
                    .strokeBorder(Ink.edge, lineWidth: MistLayout.separator)
            }
            Spacer(minLength: .zero)
            ForEach(WeekFollowUp.Filter.allCases, id: \.self) { filter in
                let active = filter == choice.filter
                Button {
                    choice.filter = filter
                    choice.id = nil
                } label: {
                    HStack(spacing: Layout.small) {
                        Text(filter.rawValue)
                        if let index { Text(index.count(filter).formatted()).monospacedDigit() }
                    }
                    .font(.callout.weight(active ? .semibold : .regular))
                    .lineLimit(1).foregroundStyle(active ? Ink.accent : Ink.secondary)
                    .padding(.horizontal, Layout.gap).frame(height: Layout.filterHeight)
                    .background(active ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(Layout.detail)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }.padding(.horizontal, Layout.inset).frame(height: Layout.tools)
    }

    private var empty: some View {
        VStack(spacing: Layout.gap) {
            if week.entries.isEmpty {
                Text(Layout.noTasks)
            } else {
                Text(choice.filter == .open && choice.query.clean.isEmpty ? Layout.noOpen : Layout.noResults)
                Button(Layout.showAll) { choice = WeekFollowSelection(filter: .all) }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent)
            }
        }.foregroundStyle(Ink.secondary)
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: MistLayout.compact) {
                    ForEach(rows) { row in
                        task(row, selected: row.id == (choice.id ?? rows.first?.id))
                    }
                }.padding(Layout.gap)
            }
            .onAppear {
                if let id = choice.id { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .background(Ink.sidebar)
    }

    private func task(_ row: Row, selected: Bool) -> some View {
        let title = row.current?.title ?? row.entry.title
        return Button { choice.id = row.id } label: {
            HStack(spacing: Layout.gap) {
                VStack(alignment: .leading, spacing: Layout.small) {
                    Text(verbatim: title).fontWeight(selected ? .semibold : .medium)
                    Text(verbatim: subtitle(row)).font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                Text(row.current?.status.label ?? WeekFollowUp.Filter.unavailable.rawValue)
                    .font(.callout).foregroundStyle(selected ? Ink.accent : Ink.secondary).fixedSize()
            }
            .padding(.horizontal, Layout.gap)
            .frame(height: Layout.height).lineLimit(1)
            .foregroundStyle(selected ? Ink.accent : Ink.primary)
            .background(selected ? Ink.selected : hovered == row.id ? Ink.wash : .clear,
                        in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title).accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { inside in hovered = inside ? row.id : nil }
    }

    private func subtitle(_ row: Row) -> String {
        if let reason = row.unavailableReason { return reason }
        guard let task = row.current else { return row.entry.origin.label }
        var parts = [task.origin.label]
        if let planned = task.planned {
            parts.append((row.moved ? Layout.changed : "") + WeekPolicy.key(planned))
        } else { parts.append(Layout.unplanned) }
        if task.title != row.entry.title { parts.append(Layout.renamed) }
        if draft.contains(task.id) { parts.append(Layout.pending) }
        return parts.joined(separator: PlanCalendarLayout.separator)
    }

    private func load(_ input: Request) async {
        let cached = rendered?.version == input.version && rendered?.start == input.start ? index : nil
        let work = Task.detached(priority: .userInitiated) { [week, items] in
            if !input.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            let all = try cached ?? WeekFollowUp(week: week, items: items)
            return (all, try all.search(input.query, filter: input.filter))
        }
        do {
            let (all, found) = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                      onCancel: { work.cancel() })
            guard !Task.isCancelled, input == request else { return }
            index = all
            rows = found
            if !found.contains(where: { $0.id == choice.id }) { choice.id = found.first?.id }
            hovered = nil
            issue = nil
            rendered = input
            Layout.log.debug("Weekly follow-up prepared, count \(found.count, privacy: .public)")
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == request else { return }
            index = cached
            issue = error.localizedDescription
            rows = []
            rendered = input
            Layout.log.error("Weekly follow-up query rejected")
        }
    }
}
