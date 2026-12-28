import SwiftUI
import IsleCore
import OSLog

/// A selection belongs to the visible preview and uses occurrence IDs, never task IDs.
struct CalendarSyncPanelPage {
    enum Filter: String, CaseIterable {
        case all = "全部", changes = "待同步", review = "需处理"
    }

    let valid: Bool
    let rows: [CalendarSyncRow]
    let selectable: [UUID]

    init(_ preview: [CalendarSyncRow], taskID: UUID? = nil, filter: Filter = .all,
         query: String = "", calendars: [String: String]) {
        valid = PlanChoiceLayout.valid(query)
        guard valid else { rows = []; selectable = []; return }
        let term = query.clean
        rows = preview.filter { row in
            guard taskID == nil || row.taskID == taskID else { return false }
            guard filter == .all || filter == row.syncFilter(in: calendars) else { return false }
            guard !term.isEmpty else { return true }
            let destination = row.calendarID.flatMap { calendars[$0] }
            let previous = row.remoteCalendarID.flatMap { calendars[$0] }
            return [row.title, row.project, row.origin.label, destination, previous].contains {
                $0?.localizedCaseInsensitiveContains(term) == true
            }
        }
        selectable = rows.compactMap { $0.canBatch(in: calendars) ? $0.id : nil }
    }

    var batch: Set<UUID> { Set(selectable.prefix(CalendarSyncPolicy.batchLimit)) }

    func selected(_ ids: Set<UUID>) -> [CalendarSyncRow] {
        guard !ids.isEmpty, ids.count <= CalendarSyncPolicy.batchLimit, ids.isSubset(of: selectable) else { return [] }
        let result = rows.filter { ids.contains($0.id) }
        guard result.count == ids.count, Set(result.map(\.id)) == ids else { return [] }
        return result
    }
}

extension CalendarSyncRow {
    /// A current occurrence is visible only in the full list. A missing or
    /// read-only destination must not inflate the actionable batch count.
    func syncFilter(in calendars: [String: String]) -> CalendarSyncPanelPage.Filter {
        if state == .current { return .all }
        return canBatch(in: calendars) ? .changes : .review
    }

    func canBatch(in calendars: [String: String]) -> Bool {
        guard let calendarID, calendars[calendarID] != nil else { return false }
        return state == .create || state == .update || state == .receive
    }

    func reviewActions(in calendars: [String: String]) -> [CalendarSyncAction] {
        let available = calendarID.flatMap { calendars[$0] } != nil
        switch state {
        case .conflict where available:
            return canUseCalendar ? [.useCalendar, .useTask, .detach] : [.useTask, .detach]
        case .current, .conflict: return [.detach]
        case .restored where available && remote != nil: return [.relink]
        case .detached where canRecreate && available && local != nil: return [.recreate]
        case .unscheduled where remote != nil && (remoteCalendarID ?? calendarID).flatMap({ calendars[$0] }) != nil:
            return [.remove]
        default: return []
        }
    }

    func destination(in calendars: [String: String]) -> String {
        typealias Copy = SyncPanelCopy
        let target = calendarID.map { calendars[$0] ?? Copy.unknown } ?? Copy.unassigned
        guard let remoteCalendarID else { return target }
        let previous = calendars[remoteCalendarID] ?? Copy.unknown
        if state == .unscheduled { return previous }
        return remoteCalendarID == calendarID ? target : previous + Copy.route + target
    }
}

private enum SyncPanelCopy {
    static let title = "任务与 Apple 日历"
    static let refresh = "刷新"
    static let search = "搜索任务、来源、项目或日历"
    static let filter = "同步状态"
    static let select = "全选可同步项"
    static let clear = "清空选择"
    static let limited = "选前 \(CalendarSyncPolicy.batchLimit) 项"
    static let close = "关闭"
    static let sync = "同步所选"
    static let scope = "手动同步只处理勾选的排期。筛选或刷新后需要重新勾选。"
    static let automatic = "自动同步已开启。改期只回到纸屿，不会改写 OmniFocus。"
    static let empty = "请核对任务来源、项目映射和搜索条件。"
    static let noChanges = "本次核对没有待同步的排期。"
    static let noReview = "本次核对没有需要处理的排期。"
    static let stale = "同步状态需要重新核对，请点「刷新」。"
    static let loading = "正在核对任务和日历…"
    static let unavailable = "请在「扩展 → Apple 日历」核对权限与同步设置后重新打开。"
    static let unknown = CalendarWriteUI.unavailable
    static let unassigned = "未指定日历"
    static let task = "纸屿排期"
    static let firstPart = "纸屿首段"
    static let blockedPart = "首段需核对"
    static let blockedPartHint = "无法接收日历改动。请核对首段起止、后续时段、任务估时与截止时间。"
    static let pinned = "排期已固定"
    static let missingBusy = "时间未核实"
    static let overlap = "时间冲突"
    static let fixedHint = "已暂停接收改期。若要采用日历时间，先在计划中心解除固定。"
    static let unknownHint = "未能完整读取任务或日历忙碌时段。已暂停接收改期，刷新后再核对。"
    static let invalidHint = "日历时段不符合排期限制。请核对起止时刻、延后与截止时间。"
    static let confirmOverlap = "采用日历时间将保留重叠安排，其他任务和日程不会移动。"
    static let adoptCalendar = "用日历时间覆盖纸屿排期，不改任务标题或 OmniFocus。"
    static let calendar = "Apple 日历"
    static let restored = "旧副本已有日程。请核对原目标日历和执行实例，身份不明确时暂停写入。"
    static let pending = "请刷新核对上次写入结果，暂不重复创建。"
    static let route = " → "
    static let dot = PlanCalendarLayout.separator
    static let noTime = "—"
    static let lineLimit = 1
    static let noticeLines = 2

    static func count(_ selected: Int, _ total: Int) -> String { "已选 \(selected) / \(total) 项" }

    static func privacy(_ includeTitles: Bool) -> String {
        includeTitles ? CalendarWriteUI.disclose : CalendarWriteUI.privateTitle
    }

    static func range(_ interval: DateInterval?) -> String {
        guard let interval, (try? CalendarSyncPolicy.check(interval)) != nil else { return noTime }
        let format = Desktop.dateFormat.year().hour().minute()
        let end = Calendar.current.isDate(interval.start, inSameDayAs: interval.end)
            ? interval.end.formatted(date: .omitted, time: .shortened) : interval.end.formatted(format)
        return interval.start.formatted(format) + PlannerLayout.rangeSeparator + end
    }

    static func times(_ row: CalendarSyncRow) -> String {
        "\(row.firstPartOnly ? firstPart : task)  \(range(row.local))\n\(calendar)  \(range(row.remote))"
    }

    static func status(_ row: CalendarSyncRow, blockedPart: Bool) -> String {
        if blockedPart { return self.blockedPart }
        guard let review = row.receiveReview else { return row.state.rawValue }
        let label: String
        switch review.reason {
        case .pinned: label = pinned
        case .unknown: label = missingBusy
        case .invalid: label = CalendarSyncRow.State.invalid.rawValue
        case .overlap: label = overlap
        }
        return review.bothChanged ? row.state.rawValue + dot + label : label
    }

    static func reason(_ review: CalendarReceiveReview) -> String {
        switch review.reason {
        case .pinned: return fixedHint
        case .unknown: return unknownHint
        case .invalid: return invalidHint
        case let .overlap(task, incoming, meetings):
            var lines = [String]()
            if let task { lines.append("与已有任务重叠  " + range(task)) }
            if let incoming { lines.append("与另一项日历改期重叠  " + range(incoming)) }
            if let first = meetings.first { lines.append("日历忙碌  " + range(first)) }
            return lines.joined(separator: "\n")
        }
    }

    static func action(_ action: CalendarSyncAction?) -> String {
        switch action {
        case .useCalendar: "采用日历时间"
        case .useTask: "采用纸屿排期"
        case .detach: "解除关联"
        case .relink: "重新关联"
        case .recreate: "重新创建"
        case .remove: "移除日程"
        case nil: sync
        }
    }
}

struct CalendarSyncPanelConfirmation {
    private typealias Copy = SyncPanelCopy
    let rows: [CalendarSyncRow]
    let action: CalendarSyncAction?
    let config: CalendarSyncConfig
    let revision: UUID
    let destination: String

    var label: String { Copy.action(action) }
    var role: ButtonRole? { action == .remove ? .destructive : nil }

    func matches(_ page: CalendarSyncPanelPage, selection: Set<UUID>, revision: UUID) -> Bool {
        guard revision == self.revision, let row = rows.first else { return false }
        if action != nil { return rows.dropFirst().isEmpty && page.rows.contains(row) }
        return page.selected(selection) == rows
    }

    var detail: String {
        let privacy = Copy.privacy(config.includeTitles)
        guard let row = rows.first else { return CalendarSyncPolicy.changed.message }
        let target = "\(row.title) → \(destination)\n\(Copy.times(row))\n\n"
        switch action {
        case .useCalendar:
            let warning = row.receiveReview.map { Copy.reason($0) + "\n" + Copy.confirmOverlap + "\n" } ?? ""
            return target + warning + Copy.adoptCalendar
        case .useTask: return target + "用纸屿排期覆盖日历改动。\n" + privacy
        case .detach: return target + "保留任务与日历日程，停止此排期的双向同步。"
        case .relink: return target + "这是清除本机副本前的原日程。恢复关联后按当前同步设置处理改期，不会新建日程。"
        case .recreate: return target + "旧日程可能仍在。确认已处理旧日程，避免重复创建。\n" + privacy
        case .remove: return target + "仅删除已关联的 Apple 日历日程，不会删除或修改任务。"
        case nil:
            let creates = rows.filter { $0.state == .create }.count
            let updates = rows.filter { $0.state == .update }.count
            let imports = rows.filter { $0.state == .receive }.count
            let summary = "新建 \(creates) 项日程，更新 \(updates) 项日程，按日历时间调整 \(imports) 项纸屿排期。"
            let prefix = rows.dropFirst().isEmpty ? target : ""
            let incoming = imports > .zero ? "\n改期只回到纸屿，不会改写 OmniFocus。" : ""
            let parts = rows.contains(where: \.firstPartOnly) ? "\n" + CalendarSyncPolicy.partsHint : ""
            return prefix + summary + incoming + parts + (creates + updates > .zero ? "\n" + privacy : "")
        }
    }
}

struct CalendarSyncPanel: View {
    private typealias Copy = SyncPanelCopy
    private typealias Page = CalendarSyncPanelPage
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var controller: CalendarSyncController
    private let taskID: UUID?
    @UIState private var opening: CalendarBusyFeed.Settings?
    @UIState private var waiting = false
    @UIState private var query = ""
    @UIState private var filter: Page.Filter
    @UIState private var selected = Set<UUID>()
    @UIState private var confirmation: CalendarSyncPanelConfirmation?
    @UIState private var changed = false

    init(model: Workspace, taskID: UUID? = nil, initialFilter: CalendarSyncPanelPage.Filter = .all) {
        controller = model.calendarSync
        self.taskID = taskID
        _filter = UIState(wrappedValue: taskID == nil ? initialFilter : .all)
    }

    private var calendars: [String: String] { controller.report?.calendars ?? [:] }

    private var page: Page {
        Page(controller.report == nil ? [] : controller.rows, taskID: taskID, filter: filter,
             query: query, calendars: calendars)
    }

    private var emptyHint: String {
        if controller.busy { return Copy.loading }
        if let problem = controller.problem { return problem }
        guard controller.report != nil else { return Copy.stale }
        guard query.clean.isEmpty else { return Copy.empty }
        switch filter {
        case .all: return Copy.empty
        case .changes: return Copy.noChanges
        case .review: return Copy.noReview
        }
    }

    private var authorized: Bool {
        guard let opening else { return false }
        return controller.config.enabled && opening == CalendarBusyFeed.settings() && CalendarBusyFeed.readable
    }

    var body: some View {
        VStack(spacing: .zero) {
            HStack(spacing: MistLayout.interval) {
                Text(Copy.title).font(.title3.weight(.semibold))
                if opening != nil {
                    Text(controller.config.automatic ? CalendarWriteUI.automatic : CalendarWriteUI.manual)
                        .font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer()
                if controller.busy { ProgressView().controlSize(.small) }
                Button(Copy.refresh) { refresh() }.disabled(opening == nil || controller.busy)
                Button(Copy.close) { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(PlannerLayout.margin)
            if opening != nil && controller.config.enabled {
                preview(page).disabled(controller.busy)
            } else {
                BlankState(symbol: CalendarBusyFeed.warningIcon, title: Copy.unavailable,
                           detail: controller.problem ?? "")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
        .mistSheet().foregroundStyle(Ink.primary)
        .task { open() }
        .onChange(of: controller.busy) {
            if controller.busy { clear() }
            else if waiting { waiting = false; refresh() }
        }
        .onChange(of: controller.rows) { clear() }
        .onChange(of: controller.report == nil) { clear() }
        .onChange(of: controller.revision) { invalidate() }
        .onChange(of: filter) { clear() }
        .onChange(of: query) { clear() }
        .onReceive(CalendarBusyFeed.changes) { _ in
            if opening != nil && !authorized { invalidate() }
        }
        .alert(confirmation?.label ?? Copy.sync, isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { ticket in
            Button(ticket.label, role: ticket.role) { submit(ticket) }
            Button(PlannerLayout.cancel, role: .cancel) {}
        } message: { ticket in Text(verbatim: ticket.detail) }
    }

    private func preview(_ page: Page) -> some View {
        let checked = page.selected(selected)
        let hint = controller.config.automatic ? Copy.automatic : Copy.scope
        let notice = changed ? CalendarSyncPolicy.changed.message : controller.problem ?? controller.message ?? hint
        return VStack(spacing: .zero) {
            if taskID == nil {
                HStack(spacing: MistLayout.interval) {
                    PlanChoiceSearch(text: $query, prompt: Copy.search)
                    Picker(Copy.filter, selection: $filter) {
                        ForEach(Page.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }.padding(.horizontal, PlannerLayout.margin).padding(.bottom, PlannerLayout.gap)
            }
            Divider()
            PlanChoiceList(valid: page.valid, empty: page.rows.isEmpty, hint: emptyHint) {
                ForEach(page.rows) { row in entry(row) }
            }
            Divider()
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                HStack(spacing: MistLayout.interval) {
                    Text(Copy.count(checked.count, page.selectable.count)).monospacedDigit()
                    if taskID == nil {
                        Button(page.selectable.count > CalendarSyncPolicy.batchLimit ? Copy.limited : Copy.select) {
                            selected = page.batch
                        }.disabled(page.selectable.isEmpty)
                        Button(Copy.clear) { clear() }.disabled(selected.isEmpty)
                    }
                    Spacer()
                    Button(Copy.sync) { confirm(checked) }.mistPrimaryAction().disabled(checked.isEmpty)
                }
                Text(Copy.privacy(controller.config.includeTitles)).foregroundStyle(Ink.secondary)
                Text(verbatim: notice)
                    .foregroundStyle(changed || controller.problem != nil ? Color.orange : Ink.secondary)
                    .lineLimit(Copy.noticeLines).help(notice)
            }.font(.callout).padding(PlannerLayout.margin)
        }
    }

    private func entry(_ row: CalendarSyncRow) -> some View {
        let route = [row.origin.label, row.project].compactMap { $0 }.joined(separator: Copy.dot)
            + Copy.route + row.destination(in: calendars)
        let chosen = selected.contains(row.id)
        let canBatch = row.canBatch(in: calendars)
        let actions = row.reviewActions(in: calendars)
        let blockedPart = row.invalidFirstPart && row.calendarID == row.remoteCalendarID
        return VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
            HStack {
                if canBatch {
                    Toggle(isOn: Binding(get: { selected.contains(row.id) }, set: { value in
                        if !value { selected.remove(row.id) }
                        else if selected.count < CalendarSyncPolicy.batchLimit { selected.insert(row.id) }
                    })) { Text(verbatim: row.title) }
                    .toggleStyle(.checkbox)
                    .disabled(!chosen && selected.count >= CalendarSyncPolicy.batchLimit)
                } else { Text(verbatim: row.title) }
                Spacer()
                Text(Copy.status(row, blockedPart: blockedPart))
                    .fixedSize().foregroundStyle(canBatch ? Ink.accent : Ink.secondary)
            }.font(.body.weight(.medium)).lineLimit(Copy.lineLimit).help(row.title)
            Text(verbatim: route).foregroundStyle(Ink.secondary)
                .lineLimit(Copy.lineLimit).truncationMode(.middle).help(route)
            Text(verbatim: Copy.times(row)).monospacedDigit().foregroundStyle(Ink.secondary)
            if blockedPart { Text(Copy.blockedPartHint).foregroundStyle(Ink.secondary) }
            if let review = row.receiveReview { Text(verbatim: Copy.reason(review)).foregroundStyle(.orange) }
            if row.state == .restored { Text(Copy.restored).foregroundStyle(Ink.secondary) }
            if row.state == .pending { Text(Copy.pending).foregroundStyle(Ink.secondary) }
            if !actions.isEmpty {
                HStack(spacing: MistLayout.interval) {
                    ForEach(actions, id: \.self) { action in
                        Button(Copy.action(action)) { confirm([row], action: action) }
                    }
                }.controlSize(.small)
            }
        }
        .font(.callout).padding(MistLayout.interval)
        .background(chosen ? Ink.selected : Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func open() {
        let settings = CalendarBusyFeed.settings()
        guard opening == nil, controller.config.enabled, settings.enabled, CalendarBusyFeed.readable else { return }
        opening = settings
        if controller.busy { waiting = true } else { refresh() }
    }

    private func clear() {
        selected.removeAll()
        confirmation = nil
    }

    private func invalidate() {
        clear()
        opening = nil
        waiting = false
    }

    private func refresh() {
        guard authorized else { invalidate(); return }
        guard !controller.busy else { return }
        clear()
        changed = false
        controller.preview()
    }

    private func confirm(_ rows: [CalendarSyncRow], action: CalendarSyncAction? = nil) {
        guard authorized else { invalidate(); return }
        guard !controller.busy, let row = rows.first else { return }
        confirmation = .init(rows: rows, action: action, config: controller.config, revision: controller.revision,
                             destination: row.destination(in: calendars))
    }

    private func submit(_ ticket: CalendarSyncPanelConfirmation) {
        guard authorized else { invalidate(); return }
        defer { clear() }
        guard !controller.busy, controller.config == ticket.config, let row = ticket.rows.first,
              ticket.matches(page, selection: selected, revision: controller.revision)
        else { changed = true; return }
        changed = false
        CalendarSyncPolicy.log.info("Confirmed calendar preview items=\(ticket.rows.count, privacy: .public)")
        if let action = ticket.action { controller.resolve(row, action: action) }
        else { controller.synchronize(ids: selected) }
    }
}
