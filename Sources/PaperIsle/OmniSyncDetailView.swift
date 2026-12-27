import SwiftUI
import IsleCore
import OSLog

enum OmniSyncUI {
    static let title = "OmniFocus 同步详情", shortTitle = "同步详情"
    static let symbol = "list.bullet.rectangle"
    static let entryHint = "查看变更、本机差异、排期冲突和失联项"
    static let width: CGFloat = 776, height: CGFloat = 496, tabs: CGFloat = 536
    static let searchWidth: CGFloat = 218, picker: CGFloat = 136, kindWidth: CGFloat = 72
    static let rowHeight: CGFloat = 54, detailWidth: CGFloat = 256, headerInset: CGFloat = 20
    static let singleLine = 1, lines = 2, errorLines = 3
    static let close = "完成", read = "立即读取", retry = "重新读取", cancelRead = "取消读取"
    static let prompt = "从 OmniFocus 读取计划", confirm = "读取并更新"
    static let kinds = "变更类型", all = "全部类型"
    static let difference = "差异", localIcon = "arrow.left.arrow.right", conflict = "冲突"
    static let noDifferences = "没有可确认的本机差异", noConflicts = "最近变更中没有排期冲突"
    static let differenceHelp = "按最近同步的任务对照计划日、时刻和预计时长。未知字段不单独计入。"
    static let conflictHelp = "同一任务的本机计划日与外部计划日分别改到不同日期。同步后沿用外部日期。"
    static let review = "核对写入…", reviewed = "上次核对…"
    static let peerDelay = Duration.seconds(1)
    static let peerPlan = "其他窗口或进程已更改本机计划，旧结果已隐藏。重新载入只读取本机存档。"
    static let expired = "无法继续显示同步详情"
    static let reviewNotice = "请先在 OmniFocus 核对原任务。读取成功后解除写入暂停，不会重发操作。"
    static let staleAccess = "OmniFocus 授权或同步设置已变化。请重新打开纸屿以加载当前设置。"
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
    private typealias Row = OmniSyncPage.Row
    private typealias Request = OmniSyncPage.Request
    private typealias Tab = OmniSyncPage.Tab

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
    @UIState private var page: OmniSyncPage?
    @UIState private var staleVersion: UUID?
    @UIState private var watchID = UUID()
    @UIState private var accessID: UUID?
    @UIState private var accessLost = false
    @UIState private var checkpointIssue: String?
    @UIState private var pendingReview: OmniSyncRecovery?
    @UIState private var showReview = false
    @UIState private var zone = TimeZone.current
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
    private var expired: Bool { staleVersion == store.generation }
    private var authorized: Bool { accessID == sync.permit.identity && !accessLost }
    private var review: OmniSyncRecovery? { sync.requiresRefresh ? pendingReview : sync.lastRecovery }
    private var rows: [Row] { page?.rows ?? [] }
    private var canClean: Bool {
        authorized && !expired && checkpointIssue == nil && OmniCleanupUI.available(model)
    }

    private var request: Request {
        Request(revision: store.generation, batch: batch?.id, zone: zone, tab: tab,
                kind: tab == .changes ? kind : nil, query: query)
    }

    var body: some View {
        VStack(spacing: .zero) {
            if model.omniEnabled && authorized {
                heading
                Divider()
                if expired {
                    BlankState(symbol: UI.warning, title: UI.expired, detail: UI.peerPlan)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    filters
                    Divider()
                    results.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    footer
                }
            } else {
                if model.omniEnabled && !accessLost {
                    ProgressView()
                } else {
                    BlankState(symbol: UI.symbol, title: UI.title,
                               detail: model.omniEnabled ? UI.staleAccess : UI.unavailable)
                }
                Button(UI.close) { dismiss() }
            }
        }
        .frame(width: UI.width, height: UI.height)
        .foregroundStyle(Ink.primary).background(Ink.sheet).paperTint()
        .task(id: sync.permit.identity) { await monitorAccess(sync.permit) }
        .task(id: [store.generation, watchID]) { await monitorStore(store.generation) }
        // A batch can finish without changing the opaque marker again.
        // Observe the transition to an uncertain result independently.
        .task(id: [sync.reading != nil, writes.busy, !authorized, sync.requiresRefresh]) {
            if authorized, sync.reading == nil, !writes.busy { await monitorWrites() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in zone = .current }
        .onChange(of: review?.id) { _, _ in showReview = false }
        .onChange(of: tab) { _, _ in expanded = nil }
        .onChange(of: model.omniEnabled) { _, active in if !active { dismiss() } }
        .onChange(of: store.generation) { _, version in
            if undo?.version != version { undo = nil }
        }
        // A link to a removed copy can change without affecting the remaining plan rows.
        .onChange(of: links.items) { _, _ in undo = nil }
        .sheet(isPresented: $showReview) {
            if authorized, !expired, let review {
                OmniSyncRecoveryView(review: review, pending: sync.requiresRefresh, store: store)
            }
        }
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
                guard model.omniEnabled, authorized, !expired, store.issue == nil, sync.canStartManual else { return }
                actionIssue = nil
                sync.startManual()
            }
        } message: { Text((sync.requiresRefresh ? UI.reviewNotice + UI.line : "") +
            PlannerLayout.refreshNotice + (store.catalog == nil ? PlannerLayout.upgrade : "")) }
    }

    private var warning: String? {
        if let issue = store.issue ?? checkpointIssue ?? actionIssue { return issue }
        if sync.reading != nil { return nil }
        let error = sync.failure ?? sync.lastFailure
        if sync.requiresRefresh { return error ?? UI.pending }
        if let error { return error }
        return activity.state.comparisonFailed ? UI.diffFailed : nil
    }

    private var canReload: Bool {
        guard store.issue == nil, !expired else { return true }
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
                if review != nil, !expired, store.issue == nil, sync.reading == nil {
                    Button(sync.requiresRefresh ? UI.review : UI.reviewed) { showReview = true }
                }
                if sync.reading != nil {
                    ProgressView().controlSize(.small)
                    Button(UI.cancelRead) { sync.cancel() }
                } else {
                    if canReload {
                        Button(UI.reload) {
                            store.reload()
                            if store.issue == nil {
                                staleVersion = nil
                                watchID = UUID()
                            }
                            actionIssue = nil
                        }.disabled(!sync.canStartManual)
                    }
                    Button(warning == nil ? UI.read : UI.retry) { confirming = true }
                        .disabled(!sync.canStartManual || store.issue != nil || expired || checkpointIssue == OmniWriteCheckpoint.Policy.concurrent.message)
                }
                Button(UI.close) { dismiss() }.keyboardShortcut(.cancelAction).themedPrimary()
            }
            HStack(spacing: PlannerLayout.gap) {
                Text(status).font(.callout).foregroundStyle(Ink.secondary).lineLimit(UI.lines).help(status)
                Spacer(minLength: .zero)
                searchField
            }
            if let warning {
                Label { Text(verbatim: warning) } icon: { Image(systemName: UI.warning) }
                    .font(.callout).foregroundStyle(.red).lineLimit(UI.errorLines).help(warning)
            }
        }
        .padding(.horizontal, UI.headerInset).padding(.vertical, PlannerLayout.gap)
    }

    private var searchField: some View {
        HStack(spacing: MistLayout.gap) {
            Image(systemName: UI.searchIcon).foregroundStyle(Ink.secondary)
            TextField(UI.search, text: $query).textFieldStyle(.plain).accessibilityLabel(UI.search)
            if !query.isEmpty { IconButton(UI.clearIcon, UI.clear) { query = "" } }
        }
        .padding(.horizontal, MistLayout.interval)
        .frame(width: UI.searchWidth, height: PlannerLayout.stripHeight)
        .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private var filters: some View {
        HStack(spacing: PlannerLayout.gap) {
            Picker(UI.shortTitle, selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { value in
                    Text(UI.count(value.rawValue, page?.count(value) ?? .zero)).tag(value)
                }
            }.navigationSegments().frame(width: UI.tabs)
            Spacer(minLength: .zero)
            if tab == .changes {
                Picker(UI.kinds, selection: $kind) {
                    Text(UI.all).tag(Changes.Kind?.none)
                    ForEach(Changes.Kind.allCases) { category in
                        Text(UI.count(category.label, page?.changes?.count(category) ?? .zero))
                            .tag(Optional(category))
                    }
                }.labelsHidden().frame(width: UI.picker).disabled(batch == nil)
            }
        }.padding(.horizontal, UI.headerInset).padding(.vertical, MistLayout.interval)
    }

    private var results: some View {
        let input = request
        return VStack(spacing: .zero) {
            if let error = store.issue {
                BlankState(symbol: UI.warning, title: UI.failed, detail: error)
            } else if rendered != input || (activity.state.comparing && (tab == .changes || tab == .conflicts)) {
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
        } else if tab == .differences {
            BlankState(symbol: UI.localIcon, title: UI.noDifferences, detail: UI.differenceHelp)
        } else if tab == .conflicts && batch != nil && !activity.state.comparisonFailed {
            BlankState(symbol: UI.doneIcon, title: UI.noConflicts, detail: UI.conflictHelp)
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
        let tasks = store.items, catalog = store.catalog, source = batch, cached = page
        let work = Task.detached(priority: .userInitiated) {
            try OmniSyncPage(input, items: tasks, catalog: catalog, batch: source, cache: cached)
        }
        let result = await withTaskCancellationHandler(operation: { await work.result }, onCancel: { work.cancel() })
        guard !Task.isCancelled, model.omniEnabled, authorized, !expired, input == request else { return }
        switch result {
        case .success(let loaded):
            issue = nil
            page = loaded
        case .failure(let error):
            issue = error.localizedDescription
            page = nil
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
                    badge(row).frame(width: UI.kindWidth, alignment: .leading)
                    VStack(alignment: .leading, spacing: MistLayout.gap) {
                        Text(verbatim: row.title).fontWeight(.medium).lineLimit(showing ? nil : UI.lines)
                        Text(verbatim: row.project ?? UI.inbox).lineLimit(showing ? nil : UI.singleLine).truncationMode(.middle)
                            .font(.callout).foregroundStyle(Ink.secondary)
                    }
                    Spacer(minLength: .zero)
                    if !showing, let summary = summary(row) {
                        Text(verbatim: summary).lineLimit(UI.lines).multilineTextAlignment(.trailing)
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

    @ViewBuilder private func badge(_ input: Row) -> some View {
        switch input {
        case .difference: Label(UI.difference, systemImage: UI.localIcon).foregroundStyle(Ink.accent)
        case .change(let row) where row.scheduleConflict:
            Label(UI.conflict, systemImage: UI.warning).foregroundStyle(.orange)
        case .change(let row): Label(row.kind.label, systemImage: row.kind.symbol).foregroundStyle(row.kind.tint)
        }
    }

    private func summary(_ input: Row) -> String? {
        if case let .difference(row) = input { return row.summary }
        guard case let .change(row) = input, row.kind != .added else { return nil }
        if row.fields.isEmpty { return row.detail }
        if row.fields == [.status] { return row.detail }
        return row.fields.map(\.label).joined(separator: UI.separator)
    }

    private func detail(_ row: Row, input: Request) -> some View {
        let item = current(row)
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text(verbatim: description(row, item: item))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !row.missing, item?.missing == false {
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

    private func description(_ input: Row, item: PlanItem?) -> String {
        if case let .difference(row) = input { return row.details.joined(separator: UI.line) }
        guard case let .change(row) = input else { return UI.stale }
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
        if !row.fields.contains(.tags), !item.tags.isEmpty {
            append(Field.tags.label, item.tags.map(\.fullName).joined(separator: UI.tagsSeparator))
        }
        if let state = store.catalog?.completionStates?[row.id], !row.fields.contains(.recurrence), state.repeating {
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
            guard model.omniEnabled, authorized, !expired, sync.reading == nil, input == request,
                  rendered == input, !row.missing, let item = current(row), !item.missing else {
                actionIssue = UI.stale
                return
            }
            do {
                try sync.permit.checkSettings()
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
            } else if tab == .differences {
                Text(UI.differenceHelp)
            } else if tab == .conflicts, let batch {
                Text(batch.changes.at.formatted(UI.date))
                Text(UI.conflictHelp)
            } else if let batch {
                Text(batch.source.rawValue + UI.separator + batch.changes.at.formatted(UI.date)).help(UI.session)
                if activity.state.latest?.changes.rows.isEmpty == true {
                    Text(UI.unchanged)
                }
            } else { Text(UI.session) }
            Spacer()
            if rendered == request, issue == nil, store.issue == nil {
                Text(UI.found(rows.count)).monospacedDigit()
                if tab == .missing && page?.missing.isEmpty == false {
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

    private func monitorAccess(_ permit: OmniAutomation.Permit) async {
        do {
            try await LocalArchiveFile<SettingsWriteLease>.monitor(home: model.files.home, allowMissing: true) {
                try permit.checkSettings()
                guard permit.current else { throw CancellationError() }
                accessLost = false
                accessID = permit.identity
            }
        } catch {
            guard !Task.isCancelled, permit.identity == sync.permit.identity else { return }
            accessLost = true
            page = nil
            cleanup = nil
            showReview = false
            confirming = false
        }
    }

    private func monitorStore(_ revision: UUID) async {
        do { try await store.monitorRevision(revision) }
        catch {
            guard !Task.isCancelled, revision == store.generation else { return }
            staleVersion = revision
            cleanup = nil
            undo = nil
            showReview = false
            confirming = false
            page = nil
            PlanArchivePolicy.log.warning("Sync detail expired after peer plan change")
        }
    }

    private func monitorWrites() async {
        typealias Policy = OmniWriteCheckpoint.Policy
        do {
            while !Task.isCancelled {
                let (events, signal) = AsyncStream<Void>.makeStream()
                let observer = try LocalArchiveFile<Policy>(home: model.files.home).observeChanges(allowMissing: true) {
                    signal.finish()
                }
                defer { observer.cancel() }
                do {
                    pendingReview = try sync.inspectCheckpoint()
                    checkpointIssue = nil
                } catch {
                    pendingReview = nil
                    checkpointIssue = (error as? Problem)?.message ?? Policy.unavailable.message
                    showReview = false
                    // Releasing a lock after interruption does not modify the
                    // marker. Only retry inspection, never the external call.
                    if checkpointIssue == Policy.concurrent.message {
                        try await Task.sleep(for: UI.peerDelay)
                        continue
                    }
                }
                var iterator = events.makeAsyncIterator()
                _ = await iterator.next()
            }
        } catch {
            if !Task.isCancelled { checkpointIssue = Policy.unavailable.message }
        }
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
