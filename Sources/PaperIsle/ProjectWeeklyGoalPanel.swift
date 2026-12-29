import IsleCore
import OSLog
import SwiftUI

/// The review supplies its own filtered rows and omits the editing action.
struct ProjectWeeklyGoalRows: View {
    private typealias Style = WeekPlanStyle
    private enum UI {
        static let project = "项目", target = "周目标", actual = "实际投入", rate = "达成率"
        static let future = "未来已排", gap = "尚需安排", change = "修改", add = "设置"
        static let idle = "近 \(ActionRules.Limits.recent) 天无实际投入，批量智能排期时同等条件下优先"
        static let priorityIcon = "arrow.up.circle"
        static let column: CGFloat = 78, actualWidth: CGFloat = 100, actionWidth: CGFloat = 54
        static let tableMinimum: CGFloat = 590
        static let scale = 0.78, single = 1
        static func edit(_ name: String) -> String { "设置「\(name)」每周投入目标" }
    }

    let rows: [ProjectWeeklyGoals.Row]
    var edit: ((ProjectWeeklyGoals.Row) -> Void)? = nil

    @ViewBuilder
    var body: some View {
        if edit == nil {
            ViewThatFits(in: .horizontal) {
                table.frame(minWidth: UI.tableMinimum, idealWidth: UI.tableMinimum)
                compactReview
            }
        } else {
            table
        }
    }

    private var table: some View {
        LazyVStack(spacing: .zero) {
            HStack(spacing: Style.gap) {
                Text(UI.project).frame(maxWidth: .infinity, alignment: .leading)
                number(UI.target)
                number(UI.actual, width: UI.actualWidth)
                number(UI.rate)
                number(UI.future)
                number(UI.gap)
                if edit != nil { Color.clear.frame(width: UI.actionWidth, height: .zero) }
            }
            .font(.caption.weight(.medium)).foregroundStyle(Ink.secondary)
            .padding(.vertical, Style.dayCountSpacing)
            ForEach(rows) { row in
                Divider()
                HStack(spacing: Style.gap) {
                    HStack(spacing: Style.gap) {
                        Text(verbatim: row.name).fontWeight(.medium)
                            .lineLimit(Style.taskTitleLines).truncationMode(.middle).help(row.name)
                        if edit != nil, row.boost {
                            Image(systemName: UI.priorityIcon).foregroundStyle(Style.amber)
                                .accessibilityLabel(UI.idle).help(UI.idle)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    number(minutes(row.targetMinutes))
                    number(PlanWorkFormat.duration(row.actualSeconds), width: UI.actualWidth)
                    number(row.rate).foregroundStyle(Ink.secondary)
                    number(minutes(row.futureMinutes))
                    number(minutes(row.gapMinutes))
                        .foregroundStyle((row.gapMinutes ?? .zero) > .zero ? Style.amber : Ink.secondary)
                    if let edit {
                        Button(row.targetMinutes == nil ? UI.add : UI.change) { edit(row) }
                            .accessibilityLabel(UI.edit(row.name))
                            .frame(width: UI.actionWidth)
                    }
                }
                .padding(.vertical, Style.dayInset)
            }
        }
        .monospacedDigit().font(.callout)
    }

    private var compactReview: some View {
        LazyVStack(alignment: .leading, spacing: Style.dayCountSpacing) {
            ForEach(rows) { row in
                Divider()
                HStack {
                    Text(verbatim: row.name).fontWeight(.medium)
                        .lineLimit(Style.taskTitleLines).truncationMode(.middle).help(row.name)
                    Spacer(minLength: Style.gap)
                    Text(row.rate).foregroundStyle(Ink.secondary)
                        .accessibilityLabel(UI.rate).accessibilityValue(row.rate).fixedSize()
                }
                HStack(spacing: Style.gap) {
                    metric(UI.target, minutes(row.targetMinutes))
                    metric(UI.actual, PlanWorkFormat.duration(row.actualSeconds))
                    metric(UI.future, minutes(row.futureMinutes))
                    metric(UI.gap, minutes(row.gapMinutes))
                }
            }
        }
        .monospacedDigit().font(.callout)
    }

    private func metric(_ title: String, _ amount: String) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            Text(title).font(.caption).foregroundStyle(Ink.secondary)
            Text(verbatim: amount).lineLimit(UI.single).minimumScaleFactor(UI.scale).help(amount)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func minutes(_ value: Int?) -> String {
        value.map(PlanTimeModel.formatMinutes) ?? PlanCalendarLayout.valueMissing
    }

    private func number(_ value: String, width: CGFloat = UI.column) -> some View {
        Text(verbatim: value).lineLimit(UI.single).minimumScaleFactor(UI.scale)
            .frame(width: width, alignment: .trailing).help(value)
    }
}

struct ProjectWeeklyGoalPanel: View {
    private typealias Style = WeekPlanStyle
    private typealias Row = ProjectWeeklyGoals.Row
    private enum UI {
        static let title = "项目每周投入目标", done = "完成", save = "保存", clear = "清除目标"
        static let search = "搜索项目", empty = "当前工作范围内没有项目", noMatch = "没有匹配的项目"
        static let unavailable = "无法查看周目标", warning = "exclamationmark.triangle", folder = "folder"
        static let scope = "按完整工作范围统计，不受临时筛选影响。目标每周重复，修改后各周按新目标对照。"
        static let rule = "达成率只计算实际投入。尚需安排从目标中扣除本周实际投入和未来已排时长。"
        static let minutes = "每周分钟数", unit = "分钟", stale = "计划已变化，原草稿未保存。请重新核对。"
        static let saved = "已更新每周目标", cleared = "已清除每周目标"
        static let width: CGFloat = 768, height: CGFloat = 504, inputWidth: CGFloat = 80, searchWidth: CGFloat = 200
        static let single = 1
        static let hint = ProjectWeeklyGoals.invalid.message
        static let searchLimit = PlannerLayout.filterLimit
        static let searchError = "搜索内容须为单行文字，最多 \(searchLimit) 个字符。"
    }

    struct Query: Equatable {
        let version: UUID
        let start: Date
        let omniEnabled: Bool
        let zone: TimeZone
    }

    /// A clock tick changes the projection but never the editing authority.
    struct Refresh: Equatable {
        let query: Query
        let minute: Date

        init(query: Query, at date: Date) {
            self.query = query
            minute = PlanPolicy.calendar.dateInterval(of: .minute, for: date)?.start ?? date
        }
    }

    @ObservedObject var store: PlanStore
    let start: Date
    let omniEnabled: Bool
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editingMinutes: Bool
    @UIState private var zone = TimeZone.current
    @UIState private var loaded: Query?
    @UIState private var snapshot: ProjectWeeklyGoalSnapshot?
    @UIState private var editing: Row?
    @UIState private var draft = ""
    @UIState private var search = ""
    @UIState private var problem: String?
    @UIState private var saveIssue: String?
    @UIState private var notice: String?

    private var query: Query {
        Query(version: store.generation, start: start, omniEnabled: omniEnabled, zone: zone)
    }

    var body: some View {
        let key = query
        TimelineView(.everyMinute) { clock in
            panel(key)
                .task(id: Refresh(query: key, at: clock.date)) { await load(key) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            zone = .current
        }
    }

    private func panel(_ key: Query) -> some View {
        VStack(alignment: .leading, spacing: Style.dayInset) {
            HStack {
                Text(UI.title).font(.title2.bold())
                Text(PlanFilter(scope: .week, focus: start).title).foregroundStyle(Ink.secondary)
                Spacer()
                Button(editing == nil ? UI.done : PlannerLayout.cancel) {
                    if editing == nil { dismiss() } else { endEditing() }
                }.keyboardShortcut(.cancelAction)
            }
            Text(UI.scope).font(.callout).foregroundStyle(Ink.secondary)
            Divider()
            Group {
                if let issue = store.issue ?? problem {
                    BlankState(symbol: UI.warning, title: UI.unavailable, detail: issue)
                } else if let snapshot, loaded == key {
                    content(snapshot, key: key)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if let row = editing, let snapshot, loaded == key, problem == nil, store.issue == nil {
                editor(row, snapshot: snapshot, key: key)
            } else {
                Text(UI.rule).font(.callout).foregroundStyle(Ink.secondary)
            }
        }
        .padding(Style.dayTop).frame(width: UI.width, height: UI.height)
        .background(Ink.sheet).foregroundStyle(Ink.primary)
        .interactiveDismissDisabled(editing != nil)
    }

    @ViewBuilder private func content(_ value: ProjectWeeklyGoalSnapshot, key: Query) -> some View {
        if value.rows.isEmpty {
            BlankState(symbol: UI.folder, title: UI.empty, detail: PlanFilter(scope: .week, focus: start).title)
        } else {
            VStack(alignment: .leading, spacing: Style.gap) {
                HStack {
                    TextField(UI.search, text: $search).textFieldStyle(.roundedBorder)
                        .frame(width: UI.searchWidth).disabled(editing != nil)
                    Spacer()
                    if let notice { Text(notice).font(.callout).foregroundStyle(Ink.secondary) }
                }
                if (try? PlanPolicy.checkInput(search, UI.search, limit: UI.searchLimit)) == nil {
                    Text(UI.searchError).foregroundStyle(Style.amber)
                } else {
                    let term = search.clean
                    let rows = term.isEmpty ? value.rows : value.rows.filter { $0.name.localizedStandardContains(term) }
                    ScrollView {
                        if rows.isEmpty {
                            Text(UI.noMatch).foregroundStyle(Ink.secondary).padding(Style.dayTop)
                        } else {
                            ProjectWeeklyGoalRows(rows: rows) { row in
                                guard editing == nil, loaded == key, query == key else { return }
                                notice = nil
                                editing = row
                                draft = row.targetMinutes.map(String.init) ?? ""
                                editingMinutes = true
                            }.disabled(editing != nil)
                        }
                    }
                }
            }
        }
    }

    private func editor(_ row: Row, snapshot: ProjectWeeklyGoalSnapshot, key: Query) -> some View {
        let minutes = try? ProjectWeeklyGoals.parse(draft)
        return VStack(alignment: .leading, spacing: Style.gap) {
            HStack(spacing: Style.dayInset) {
                Text(verbatim: row.name).fontWeight(.semibold).lineLimit(UI.single)
                    .truncationMode(.middle).help(row.name)
                Spacer(minLength: .zero)
                TextField(UI.minutes, text: $draft).textFieldStyle(.roundedBorder)
                    .frame(width: UI.inputWidth).focused($editingMinutes)
                    .onChange(of: draft) { _, _ in saveIssue = nil }
                Text(UI.unit)
                if row.targetMinutes != nil {
                    Button(UI.clear) { save(row, minutes: nil, snapshot: snapshot, key: key) }
                }
                Button(UI.save) {
                    guard let minutes else { return }
                    save(row, minutes: minutes, snapshot: snapshot, key: key)
                }
                .keyboardShortcut(.defaultAction).disabled(minutes == nil || minutes == row.targetMinutes)
            }
            Text(saveIssue ?? UI.hint).font(.callout)
                .foregroundStyle(saveIssue != nil || (!draft.isEmpty && minutes == nil) ? Style.amber : Ink.secondary)
        }
    }

    private func endEditing() {
        editing = nil
        draft = ""
        saveIssue = nil
    }

    private func save(_ row: Row, minutes: Int?, snapshot: ProjectWeeklyGoalSnapshot, key: Query) {
        guard query == key, loaded == key, key.zone == .current, snapshot.version == key.version,
              editing?.id == row.id else { saveIssue = UI.stale; return }
        do {
            try store.setWeeklyGoal(project: row.id, minutes: minutes, snapshot: snapshot, omniEnabled: omniEnabled)
            endEditing()
            notice = minutes == nil ? UI.cleared : UI.saved
        } catch {
            saveIssue = error.localizedDescription
            PlanArchivePolicy.log.notice("Weekly project goal update rejected")
        }
    }

    private func load(_ key: Query) async {
        guard !Task.isCancelled, key == query else { return }
        // Keep the current rows, focus and draft until the fresh totals arrive.
        // A changed project scope, revision or time zone still invalidates them.
        if loaded != key {
            if editing != nil { endEditing(); notice = UI.stale }
            loaded = nil
            snapshot = nil
        }
        problem = nil
        do {
            let value = try await store.weeklyGoals(start: key.start, omniEnabled: key.omniEnabled)
            guard !Task.isCancelled, query == key, value.version == key.version else { return }
            loaded = key
            snapshot = value
            try await store.monitorRevision(key.version)
        } catch {
            guard !Task.isCancelled, query == key else { return }
            endEditing()
            snapshot = nil
            problem = error.localizedDescription
            PlanArchivePolicy.log.warning("Weekly project goals unavailable or outdated")
        }
    }
}
