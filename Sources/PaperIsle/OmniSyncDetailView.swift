import SwiftUI
import IsleCore
import OSLog

enum OmniSyncUI {
    static let title = "OmniFocus 同步详情", shortTitle = "同步详情"
    static let symbol = "list.bullet.rectangle"
    static let entryHint = "查看上次同步、任务变更和当前失联项"
    static let width: CGFloat = 776, height: CGFloat = 482, tabs: CGFloat = 228
    static let searchWidth: CGFloat = 218, picker: CGFloat = 122, kindWidth: CGFloat = 72
    static let rowHeight: CGFloat = 54, detailWidth: CGFloat = 256, headerInset: CGFloat = 20
    static let singleLine = 1, lines = 2, errorLines = 3
    static let close = "完成", read = "立即读取", retry = "重新读取", cancelRead = "取消读取"
    static let prompt = "从 OmniFocus 读取计划", confirm = "读取并更新"
    static let changes = "最近变更", missing = "当前失联", kinds = "变更类型", all = "全部类型"
    static let search = "搜索任务、旧名称或项目", clear = "清除搜索", reset = "清除筛选"
    static let separator = "  ·  ", line = "\n", inbox = "收件箱"
    static let searchIcon = "magnifyingglass", clearIcon = "xmark.circle.fill"
    static let disclosure = "chevron.right", expanded = "chevron.down"
    static let locate = "在项目中定位", open = "在 OmniFocus 打开"
    static let oldName = "原任务名", oldProject = "原项目", localDay = "本机计划日"
    static let lastStatus = "失联前状态", none = "无", tagsSeparator = "、"
    static let externalRule = "在 OmniFocus 中查看", history = "历史实例"
    static let unplanned = "未排期"
    static let first = "已建立首次对照", waiting = "还没有读取过任务"
    static let notRead = "本次运行尚未读取", stored = "已载入上次保存的任务。下次读取时会与本机副本比较。"
    static let firstHelp = "首次读取只建立本机副本。下次同步后，这里会显示发生变化的任务。"
    static let waitingHelp = "点击“立即读取”获取项目、标签和任务。读取不会改动 OmniFocus。"
    static let noChanges = "没有新的任务变更", unchanged = "上次成功读取没有新变化"
    static let session = "只保留本次运行中最近一批任务变更，退出纸屿后清空。"
    static let noMissing = "没有失联任务", missingHelp = "失联任务保留在本机，已从日历和报告隐藏。同一任务恢复后会自动显示。"
    static let noMatch = "没有匹配的任务", noMatchHelp = "可按原名、现名或项目路径查找。"
    static let failed = "无法显示变更", diffFailed = "计划已保存，暂时无法比较本次变更。"
    static let last = "上次成功 ", next = "下次读取 ", nextRetry = "下次重试 "
    static let paused = "自动读取已暂停", running = "正在读取…", pending = "先在 OmniFocus 核对原任务，然后手动读取。核对前暂停写入。"
    static let verifying = "写入待核对，已暂停写入", reload = "重新载入本机计划"
    static let manual = "手动读取", scheduled = "前台读取", background = "后台读取"
    static let stale = "任务已变化，当前记录无法定位。", unavailable = "请先启用 OmniFocus 扩展。"
    static let warning = "exclamationmark.circle", doneIcon = "checkmark.circle"
    static let date = TaskPanelLayout.date.second()
    static func totals(_ tasks: Int, _ projects: Int) -> String { "\(projects) 个项目、\(tasks) 项任务" }
    static func count(_ title: String, _ number: Int) -> String { "\(title)  \(number)" }
    static func found(_ number: Int) -> String { "\(number) 项" }
}

private extension OmniSyncChanges.Kind {
    var symbol: String {
        switch self {
        case .added: "plus.circle"
        case .completed: "checkmark.circle"
        case .reopened: "arrow.uturn.backward.circle"
        case .cancelled: "minus.circle"
        case .modified: "pencil.circle"
        case .missing: "exclamationmark.circle"
        case .restored: "arrow.clockwise.circle"
        }
    }

    var tint: Color {
        switch self {
        case .completed, .restored: Ink.completion
        case .cancelled: Ink.secondary
        case .missing: .orange
        default: Ink.accent
        }
    }
}

struct OmniSyncDetailView: View {
    private typealias UI = OmniSyncUI
    private typealias Changes = OmniSyncChanges
    private typealias Row = Changes.Row
    private enum Tab: Hashable { case changes, missing }
    private struct Request: Hashable {
        let revision: UUID
        let batch: UUID?
        let tab: Tab
        let kind: Changes.Kind?
        let query: String
    }

    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    @ObservedObject private var transfer: TaskTransfer
    @ObservedObject private var activity: OmniSyncActivity
    private let reveal: ((UUID) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @UIState private var tab: Tab = .changes
    @UIState private var kind: Changes.Kind?
    @UIState private var query = ""
    @UIState private var confirming = false
    @UIState private var expanded: String?
    @UIState private var issue: String?
    @UIState private var actionIssue: String?
    @UIState private var rendered: Request?
    @UIState private var rows = [Row]()
    @UIState private var missing = [Row]()
    @UIState private var missingRevision: UUID?
    @UIState private var displayedChanges: Changes?
    @UIState private var cleanup: OmniCleanupUI.Request?
    @UIState private var undo: PlanStore.MissingUndo?

    init(model: Workspace, reveal: ((UUID) -> Void)? = nil) {
        self.model = model
        self.store = model.plans
        self.links = model.taskLinks
        self.activity = model.plans.syncActivity
        self.sync = model.omniRefresh
        self.writes = model.omniWrites
        self.transfer = model.taskTransfer
        self.reveal = reveal
    }

    private var batch: OmniSyncActivity.Batch? { activity.state.lastChanges }
    private var canClean: Bool {
        OmniCleanupUI.available(model)
    }

    private var request: Request {
        Request(revision: store.generation, batch: batch?.id, tab: tab,
                kind: tab == .changes ? kind : nil, query: query)
    }

    var body: some View {
        VStack(spacing: .zero) {
            if model.omniEnabled {
                heading
                Divider()
                filters
                Divider()
                results.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                footer
            } else {
                BlankState(symbol: UI.symbol, title: UI.title, detail: UI.unavailable)
                Button(UI.close) { dismiss() }
            }
        }
        .frame(width: UI.width, height: UI.height)
        .foregroundStyle(Ink.primary).background(Ink.sheet).paperTint()
        .onChange(of: model.omniEnabled) { _, active in if !active { dismiss() } }
        .onChange(of: store.generation) { _, version in
            if undo?.version != version { undo = nil }
        }
        // A link to a removed copy can change without affecting the remaining plan rows.
        .onChange(of: links.items) { _, _ in undo = nil }
        .sheet(item: $cleanup) { input in
            OmniMissingCleanupSheet(model: model, request: input) { token in
                undo = token
                expanded = nil
                actionIssue = nil
                cleanup = nil
            }
        }
        .alert(UI.prompt, isPresented: $confirming) {
            Button(PlannerLayout.cancel, role: .cancel) {}
            Button(UI.confirm) {
                guard model.omniEnabled, store.issue == nil, sync.canStartManual else { return }
                actionIssue = nil
                sync.startManual()
            }
        } message: { Text(PlannerLayout.refreshNotice + (store.catalog == nil ? PlannerLayout.upgrade : "")) }
    }

    private var warning: String? {
        if let issue = store.issue ?? actionIssue { return issue }
        if sync.reading != nil { return nil }
        let error = sync.failure ?? sync.lastFailure
        if sync.requiresRefresh { return error ?? UI.pending }
        if let error { return error }
        return activity.state.comparisonFailed ? UI.diffFailed : nil
    }

    private var canReload: Bool {
        guard store.issue == nil else { return true }
        guard let error = actionIssue ?? sync.lastFailure else { return false }
        return error == PlanArchivePolicy.stale.message || error == PlanArchivePolicy.unavailable.message ||
            error == TaskLinkArchivePolicy.stale.message || error == TaskLinkArchivePolicy.unavailable.message
    }

    private var status: String {
        var parts = [String]()
        if let date = store.lastSync {
            parts.append(UI.last + date.formatted(UI.date))
            if let catalog = store.catalog { parts.append(UI.totals(catalog.taskIDs.count, catalog.projects.count)) }
        }
        if sync.requiresRefresh { parts.append(UI.verifying) }
        if sync.reading != nil { parts.append(UI.running) }
        else if sync.requiresRefresh { return parts.joined(separator: UI.separator) }
        else if sync.paused { parts.append(UI.paused) }
        else if let at = sync.nextAttempt {
            parts.append((sync.failure == nil ? UI.next : UI.nextRetry) + at.formatted(TaskPanelLayout.date))
        } else if model.extensions.refresh == .manual { parts.append(UI.manual) }
        else {
            parts.append((model.extensions.background ? UI.background : UI.scheduled) + UI.separator + model.extensions.refresh.title)
        }
        return parts.joined(separator: UI.separator)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(spacing: PlannerLayout.gap) {
                Text(UI.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if sync.reading != nil {
                    ProgressView().controlSize(.small)
                    Button(UI.cancelRead) { sync.cancel() }
                } else {
                    if canReload {
                        Button(UI.reload) {
                            store.reload()
                            actionIssue = nil
                        }.disabled(!sync.canStartManual)
                    }
                    Button(warning == nil ? UI.read : UI.retry) { confirming = true }
                        .disabled(!sync.canStartManual || store.issue != nil)
                }
                Button(UI.close) { dismiss() }.keyboardShortcut(.cancelAction).themedPrimary()
            }
            Text(status).font(.callout).foregroundStyle(Ink.secondary).lineLimit(UI.lines)
            if let warning {
                Label { Text(verbatim: warning) } icon: { Image(systemName: UI.warning) }
                    .font(.callout).foregroundStyle(.red).lineLimit(UI.errorLines).help(warning)
            }
        }
        .padding(.horizontal, UI.headerInset).padding(.vertical, PlannerLayout.gap)
    }

    private var filters: some View {
        HStack(spacing: PlannerLayout.gap) {
            Picker(UI.shortTitle, selection: $tab) {
                Text(UI.count(UI.changes, displayedChanges?.rows.count ?? .zero)).tag(Tab.changes)
                Text(UI.count(UI.missing, missing.count)).tag(Tab.missing)
            }.pickerStyle(.segmented).labelsHidden().frame(width: UI.tabs)
            if tab == .changes {
                Picker(UI.kinds, selection: $kind) {
                    Text(UI.all).tag(Changes.Kind?.none)
                    ForEach(Changes.Kind.allCases) { category in
                        Text(UI.count(category.label, displayedChanges?.count(category) ?? .zero))
                            .tag(Optional(category))
                    }
                }.labelsHidden().frame(width: UI.picker).disabled(batch == nil)
            }
            Spacer()
            HStack(spacing: MistLayout.gap) {
                Image(systemName: UI.searchIcon).foregroundStyle(Ink.secondary)
                TextField(UI.search, text: $query).textFieldStyle(.plain).accessibilityLabel(UI.search)
                if !query.isEmpty { IconButton(UI.clearIcon, UI.clear) { query = "" } }
            }
            .padding(.horizontal, MistLayout.interval)
            .frame(width: UI.searchWidth, height: PlannerLayout.stripHeight)
            .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        }.padding(.horizontal, UI.headerInset).padding(.vertical, MistLayout.interval)
    }

    private var results: some View {
        let input = request
        return VStack(spacing: .zero) {
            if let error = store.issue {
                BlankState(symbol: UI.warning, title: UI.failed, detail: error)
            } else if rendered != input || (activity.state.comparing && tab == .changes && batch == nil) {
                ProgressView().controlSize(.small)
            } else if let issue {
                BlankState(symbol: UI.warning, title: UI.failed, detail: issue)
                Button(UI.reset) { reset() }
            } else if rows.isEmpty {
                empty
            } else {
                ScrollView {
                    LazyVStack(spacing: .zero) {
                        ForEach(rows) { row in
                            entry(row, input: input)
                            Divider()
                        }
                    }.padding(.horizontal, UI.headerInset)
                }.id(input)
            }
        }
        .task(id: input) { await load(input) }
    }

    @ViewBuilder private var empty: some View {
        if !query.isEmpty || (tab == .changes && kind != nil) {
            BlankState(symbol: UI.searchIcon, title: UI.noMatch, detail: UI.noMatchHelp)
            Button(UI.reset) { reset() }
        } else if tab == .missing {
            BlankState(symbol: UI.doneIcon, title: UI.noMissing, detail: UI.missingHelp)
        } else if store.lastSync == nil {
            BlankState(symbol: UI.symbol, title: UI.waiting, detail: UI.waitingHelp)
        } else if activity.state.comparisonFailed {
            BlankState(symbol: UI.warning, title: UI.failed, detail: UI.diffFailed)
        } else if activity.state.latest == nil {
            BlankState(symbol: UI.symbol, title: UI.notRead, detail: UI.stored)
        } else if activity.state.latest?.changes.firstRead == true {
            BlankState(symbol: UI.doneIcon, title: UI.first, detail: UI.firstHelp)
        } else {
            BlankState(symbol: UI.doneIcon, title: UI.noChanges, detail: UI.session)
        }
    }

    private func reset() {
        query = ""
        kind = nil
    }

    private func load(_ input: Request) async {
        guard model.omniEnabled, store.issue == nil, input == request else { return }
        let tasks = store.items, source = batch?.changes
        let cached = missingRevision == input.revision ? missing : nil
        let compared = cached != nil && rendered?.batch == input.batch ? displayedChanges : nil
        let work = Task.detached(priority: .userInitiated) {
            let lost = try cached ?? Changes.missing(in: tasks)
            let changes = try compared ?? source?.retainingMissing(lost)
            let filtered = try Changes.search(input.query, in: input.tab == .changes ? changes?.rows ?? [] : lost,
                                              kind: input.kind)
            return (lost, changes, filtered)
        }
        let result = await withTaskCancellationHandler(operation: { await work.result }, onCancel: { work.cancel() })
        guard !Task.isCancelled, model.omniEnabled, input == request else { return }
        switch result {
        case .success(let (lost, changes, filtered)):
            issue = nil
            missing = lost
            missingRevision = input.revision
            displayedChanges = changes
            rows = filtered
        case .failure(let error):
            issue = error.localizedDescription
            displayedChanges = nil
            rows = []
        }
        if let expanded, !rows.contains(where: { $0.id == expanded }) { self.expanded = nil }
        actionIssue = nil
        rendered = input
    }

    private func entry(_ row: Row, input: Request) -> some View {
        let showing = expanded == row.id
        return VStack(alignment: .leading, spacing: .zero) {
            Button { expanded = showing ? nil : row.id } label: {
                HStack(spacing: PlannerLayout.gap) {
                    Label(row.kind.label, systemImage: row.kind.symbol)
                        .foregroundStyle(row.kind.tint).frame(width: UI.kindWidth, alignment: .leading)
                    VStack(alignment: .leading, spacing: MistLayout.gap) {
                        Text(verbatim: row.title).fontWeight(.medium).lineLimit(showing ? nil : UI.lines)
                        Text(verbatim: row.project ?? UI.inbox).lineLimit(showing ? nil : UI.singleLine).truncationMode(.middle)
                            .font(.callout).foregroundStyle(Ink.secondary)
                    }
                    Spacer(minLength: .zero)
                    if !showing, row.kind != .added {
                        Text(verbatim: summary(row)).lineLimit(UI.lines).multilineTextAlignment(.trailing)
                            .font(.callout).foregroundStyle(Ink.secondary)
                            .frame(maxWidth: UI.detailWidth, alignment: .trailing)
                    }
                    Image(systemName: showing ? UI.expanded : UI.disclosure)
                        .font(.caption).foregroundStyle(Ink.secondary)
                }.frame(minHeight: UI.rowHeight).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if showing { detail(row, input: input) }
        }
    }

    private func summary(_ row: Row) -> String {
        if row.fields.isEmpty { return row.detail }
        if row.fields == [.status] { return row.detail }
        return row.fields.map(\.label).joined(separator: UI.separator)
    }

    private func detail(_ row: Row, input: Request) -> some View {
        let item = current(row)
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text(verbatim: description(row, item: item))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if row.kind != .missing, item?.missing == false {
                HStack {
                    if reveal != nil, store.catalog != nil {
                        Button(UI.locate) { navigate(row, input: input, local: true) }
                    }
                    Button(UI.open) { navigate(row, input: input, local: false) }
                }.disabled(sync.reading != nil || store.issue != nil)
            }
        }
        .font(.callout).foregroundStyle(Ink.secondary)
        .padding(.leading, UI.kindWidth + PlannerLayout.gap)
        .padding(.bottom, PlannerLayout.gap)
    }

    private func description(_ row: Row, item: PlanItem?) -> String {
        typealias Field = Changes.Field
        var lines = row.transitions
        if row.kind == .missing || (row.kind == .completed && row.fields.isEmpty) { lines.append(row.detail) }
        func append(_ label: String, _ value: String) { lines.append(label + UI.separator + value) }
        if let old = row.previousTitle { append(UI.oldName, old) }
        if row.fields.contains(.project) { append(UI.oldProject, row.previousProject ?? UI.inbox) }
        guard let item else { return UI.stale }
        if item.missing {
            append(UI.lastStatus, item.status.label)
        } else if !row.fields.contains(.status) {
            append(Field.status.label, item.status.label)
        }
        if row.fields.contains(.parent) {
            let parent = store.catalog?.parents[row.id].flatMap { id in store.items.first { $0.remoteID == id } }
            append(Field.parent.label, parent?.title ?? UI.none)
        }
        if row.fields.contains(.tags) || !item.tags.isEmpty {
            append(Field.tags.label, item.tags.isEmpty ? UI.none : item.tags.map(\.fullName).joined(separator: UI.tagsSeparator))
        }
        if let state = store.catalog?.completionStates?[row.id], row.fields.contains(.recurrence) || state.repeating {
            let rule = state.past ? UI.history : state.recurrence?.summary ?? (state.repeating ? UI.externalRule : UI.none)
            append(Field.recurrence.label, rule)
        }
        append(UI.localDay, item.planned?.formatted(Desktop.dateFormat.year()) ?? UI.unplanned)
        if let due = item.due, !row.fields.contains(.due) { append(Field.due.label, due.formatted(UI.date.year())) }
        return lines.joined(separator: UI.line)
    }

    private func current(_ row: Row) -> PlanItem? {
        store.items.first { $0.id == row.itemID && $0.remoteID == row.id }
    }

    private func navigate(_ row: Row, input: Request, local: Bool) {
        Task { @MainActor in
            guard model.omniEnabled, sync.reading == nil, input == request,
                  rendered == input, row.kind != .missing, let item = current(row), !item.missing else {
                actionIssue = UI.stale
                return
            }
            do {
                try store.checkRevision(input.revision)
                actionIssue = nil
                if local { reveal?(item.id) }
                else { try await model.openOmni(item) }
            } catch { actionIssue = error.localizedDescription }
        }
    }

    private var footer: some View {
        HStack(spacing: MistLayout.interval) {
            if tab == .missing {
                if let undo, undo.version == store.generation {
                    Text(OmniCleanupUI.cleaned(undo.count))
                    Button(OmniCleanupUI.undo) { restore(undo) }.disabled(!canClean)
                } else {
                    Text(UI.missingHelp)
                }
            } else if let batch {
                Text(batch.source.rawValue + UI.separator + batch.changes.at.formatted(UI.date)).help(UI.session)
                if activity.state.latest?.changes.rows.isEmpty == true {
                    Text(UI.unchanged)
                }
            } else { Text(UI.session) }
            Spacer()
            if rendered == request, issue == nil, store.issue == nil {
                Text(UI.found(rows.count)).monospacedDigit()
                if tab == .missing && !missing.isEmpty {
                    Button(OmniCleanupUI.entry) {
                        guard canClean, rendered == request else { return }
                        actionIssue = nil
                        cleanup = .init(id: store.generation, query: query)
                    }
                    .disabled(!canClean || rows.isEmpty)
                    .help(OmniCleanupUI.entryHelp)
                }
            }
        }
        .font(.callout).foregroundStyle(Ink.secondary)
        .padding(.horizontal, UI.headerInset).padding(.vertical, PlannerLayout.gap)
    }

    private func restore(_ token: PlanStore.MissingUndo) {
        guard canClean, undo?.version == token.version else { return }
        do {
            try store.undoMissing(token)
            undo = nil
            actionIssue = nil
        } catch {
            actionIssue = error.localizedDescription
            PlanArchivePolicy.log.warning("Cannot restore removed missing copies")
        }
    }
}
