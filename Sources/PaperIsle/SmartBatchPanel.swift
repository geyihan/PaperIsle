import SwiftUI
import IsleCore
import OSLog

/// Existing planner sheet on the week page, inline in the evening wrap-up.
struct SmartBatchPanel: View {
    private enum UI {
        static let size = CGSize(width: 716, height: 496)
        static let weekends = "包含周末", refresh = "重新计算", refreshSymbol = "arrow.clockwise"
        static let cancel = "返回", checking = "正在复核日程与容量…", loading = "正在安排可用时段…"
        static let changed = "日程或排期已变化，未应用任何调整。请重新计算。"
        static let stale = "任务、来源或时区已变化，请返回后重新选择。"
        static let remote = "OmniFocus 需要刷新。可取消勾选外部任务后继续。"
        static let unavailable = "暂时无法核对排期，已保留原安排。"
        static let noUndo = "日历关联记录不可读，本次排期无法撤销。"
        static let empty = "勾选要安排的任务"
        static let uncovered = "未计入 Apple 日历", covered = "已核对 Apple 日历"
        static let project = "沿用项目排期偏好，OmniFocus 仅连续安排。"
        static let local = "不写回 OmniFocus，原估时与实际用时不变。"
        static let automatic = "Apple 日历沿用现有同步设置，分段仅同步首段。"
        static let pause: Duration = .milliseconds(250)
        static let noteLines = 2
        static let selectAvailable = "选择可预排项"
        static let gapHelp = "本次安排只填新增分钟。未估时的分段任务填写含未来已排的剩余总量。"
        static let closingHelp = "保留已有分段，本次只补缺口。未估时的分段任务填写含未来已排的剩余总量。"
        static let selectAll = "全选", clear = "取消全选"
        static let firstGroup = "选择前 \(SmartBatchRequest.maximumCount) 项"
        static let limited = "每批最多 \(SmartBatchRequest.maximumCount) 项"
        static func selected(_ count: Int) -> String { "已选 \(count) 项" }
        static func confirm(_ count: Int) -> String { "应用 \(count) 项" }
        static func preserved(_ count: Int) -> String { "\(count) 项保持原安排" }
        static func saved(_ count: Int, kept: Int) -> String {
            let suffix = kept > .zero ? PlanCalendarLayout.separator + preserved(kept) : ""
            return "已安排 \(count) 项任务" + suffix
        }
    }

    private struct CalendarState: Equatable, Sendable {
        let settings = CalendarBusyFeed.settings()
        let mirrors: UUID?
        let readable: Bool

        init() {
            mirrors = settings.enabled ? CalendarMirrorIndex.current.revision : nil
            readable = settings.enabled && CalendarBusyFeed.readable
        }
    }

    private struct Preview {
        let plan: SmartBatchPlan
        let calendar: CalendarState
        let draft: SmartBatchPanelDraft
        let rows: [UUID: SmartBatchPlan.Row]
    }

    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    private let input: SmartBatchInput
    private let validateSource: () throws -> Void
    private let inspect: ((PlanItem) -> Void)?
    private let cancel: () -> Void
    private let finish: (String) -> Void
    @UIState private var draft: SmartBatchPanelDraft
    @UIState private var preview: Preview?
    @UIState private var previousDays = [SmartBatchPlan.Day]()
    @UIState private var issue: String?
    @UIState private var refresh = UUID()
    @UIState private var confirming = false

    init(model: Workspace, store: PlanStore, input: SmartBatchInput,
         validateSource: @escaping () throws -> Void = {}, inspect: ((PlanItem) -> Void)? = nil,
         cancel: @escaping () -> Void, finish: @escaping (String) -> Void) {
        self.model = model
        self.store = store
        self.sync = model.omniRefresh
        self.input = input
        self.validateSource = validateSource
        self.inspect = inspect
        self.cancel = cancel
        self.finish = finish
        _draft = State(initialValue: SmartBatchPanelDraft(input: input))
    }

    private var live: Bool {
        input.version == store.generation && input.zone == .current && store.issue == nil &&
            input.omniEnabled == model.omniEnabled
    }

    private var pendingRemote: Bool {
        (!input.omniEnabled || sync.requiresRefresh) && !input.remoteIDs.isDisjoint(with: draft.selected)
    }

    private var current: Preview? {
        guard live, !pendingRemote, let preview, draft == preview.draft else { return nil }
        return preview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack(spacing: PlannerLayout.gap) {
                Text(input.source.rawValue).font(.title3.weight(.semibold))
                Text(UI.selected(draft.selected.count)).monospacedDigit().foregroundStyle(Ink.secondary)
                Spacer(minLength: .zero)
                Toggle(UI.weekends, isOn: $draft.weekends).toggleStyle(.checkbox).disabled(!live)
                Button(UI.refresh, systemImage: UI.refreshSymbol, action: reload)
                    .labelStyle(.iconOnly).help(UI.refresh).disabled(!live)
            }
            Divider()
            if live {
                content
            } else {
                Text(UI.stale).foregroundStyle(PlanCalendarLayout.amber)
                Spacer()
            }
            Divider()
            footer
        }
        .padding(PlannerLayout.margin)
        .frame(width: UI.size.width, height: UI.size.height, alignment: .topLeading)
        .disabled(confirming)
        .interactiveDismissDisabled(confirming)
        .onChange(of: draft) { _, _ in reload() }
        .onChange(of: sync.requiresRefresh) { _, _ in reload() }
        .onReceive(CalendarBusyFeed.changes) { _ in
            // Invalidate any outstanding read. A replacement preview never
            // inherits the confirmation attached to a prior snapshot.
            reload()
        }
        .task(id: refresh) { await load(refresh) }
        .task(id: confirming) { if confirming { await confirm() } }
    }

    private var content: some View {
        let shown = current
        let all = input.items.count <= SmartBatchRequest.maximumCount
        let select = all ? (input.usesRemainder ? UI.selectAvailable : UI.selectAll) : UI.firstGroup
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Button(draft.selected.isEmpty ? select : UI.clear) {
                    let weekends = draft.weekends
                    draft = draft.selected.isEmpty ? SmartBatchPanelDraft(input: input, selectFirst: true)
                        : SmartBatchPanelDraft(items: [])
                    draft.weekends = weekends
                }
                .buttonStyle(.plain).foregroundStyle(Ink.accent)
                if !all { Text(UI.limited).foregroundStyle(Ink.secondary) }
                Spacer()
                if pendingRemote {
                    Text(UI.remote).foregroundStyle(PlanCalendarLayout.amber)
                } else if let issue {
                    Text(issue).foregroundStyle(PlanCalendarLayout.amber).lineLimit(UI.noteLines).help(issue)
                } else if draft.selected.isEmpty {
                    Text(UI.empty).foregroundStyle(Ink.secondary)
                } else if let plan = shown?.plan {
                    if plan.receipts == nil {
                        Text(UI.noUndo).foregroundStyle(PlanCalendarLayout.amber)
                    } else {
                        Text(plan.usedCalendar ? UI.covered : UI.uncovered).foregroundStyle(Ink.secondary)
                    }
                    if plan.count < plan.rows.count {
                        Text(UI.preserved(plan.rows.count - plan.count)).foregroundStyle(PlanCalendarLayout.amber)
                    }
                } else {
                    ProgressView().controlSize(.small)
                    Text(UI.loading).foregroundStyle(Ink.secondary)
                }
            }.font(.callout)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                    if let plan = shown?.plan {
                        SmartBatchCapacity(days: plan.days, includeWeekends: draft.weekends)
                    } else if !previousDays.isEmpty && (!draft.durations.isEmpty || !draft.reservations.isEmpty) {
                        // Do not shift the edited text field under the pointer
                        // or present obsolete figures while recomputing.
                        SmartBatchCapacity(days: previousDays, includeWeekends: draft.weekends).hidden()
                    }
                    PlannerTaskRows(input.items, hierarchy: input.hierarchy, item: \.self, locked: true) { item in
                        SmartBatchTaskRow(input: input, inspect: inspect, item: item, row: shown?.rows[item.id], draft: $draft,
                                          catalog: input.omniEnabled ? store.catalog : nil,
                                          settings: store.preferences.effectiveCapacity)
                    }
                }
            }
        }
    }

    private var footer: some View {
        let count = current?.plan.count ?? .zero
        return HStack(spacing: MistLayout.interval) {
            if confirming {
                ProgressView().controlSize(.small)
                Text(UI.checking)
            } else {
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    Text(input.source == .evening ? UI.closingHelp : (input.usesRemainder ? UI.gapHelp : UI.project))
                    Text(UI.local)
                    Text(UI.automatic)
                }
                .font(.caption).foregroundStyle(Ink.secondary)
            }
            Spacer(minLength: .zero)
            Button(UI.cancel, action: cancel).keyboardShortcut(.cancelAction)
            Button(UI.confirm(count)) { confirming = true }
                .mistPrimaryAction().disabled(count == .zero)
        }
    }

    private func reload() {
        issue = nil
        if let preview { previousDays = preview.plan.days }
        preview = nil
        refresh = UUID()
    }

    private func load(_ token: UUID) async {
        guard live, !pendingRemote, !draft.selected.isEmpty, !confirming else { return }
        do {
            try await Task.sleep(for: UI.pause)
            let value = try await search(token: token)
            try Task.checkCancellation()
            guard token == refresh, live, value.draft == draft else { return }
            preview = value
            PlanArchivePolicy.log.debug("Smart batch preview ready, scheduled=\(value.plan.count)")
        } catch {
            guard !Task.isCancelled, token == refresh else { return }
            issue = (error as? Problem)?.message ?? UI.unavailable
            PlanArchivePolicy.log.warning("Smart batch preview unavailable")
        }
    }

    private func search(token: UUID, checking prior: Preview? = nil) async throws -> Preview {
        try validateSource()
        let state = CalendarState()
        guard live, !pendingRemote, token == refresh, !model.inProgress, !model.omniWrites.busy, sync.reading == nil,
              prior == nil || (prior?.calendar == state && prior?.draft == draft) else {
            throw Problem(UI.changed)
        }
        let archive = GanttLagArchive(home: store.reportHome)
        let check = store.reviewRevisionCheck()
        let previous = prior?.plan.lags
        let original = prior?.plan.request
        let items = store.items, constraints = store.catalog
        let catalog = input.omniEnabled ? constraints : nil
        let preferences = store.preferences, dependencies = store.dependencies
        let snapshot = draft
        let worker = Task.detached(priority: .userInitiated) { [input] in
            try Task.checkCancellation()
            try check()
            if let previous { try archive.check(previous) }
            // Confirm the exact displayed request, including its identity. A
            // new request is created only when a new draft needs a preview.
            let request = try original ?? snapshot.request(for: input)
            var seen = Set<String>(), options = [String: SmartSlotOptions]()
            for item in input.items where snapshot.selected.contains(item.id) {
                try Task.checkCancellation()
                guard let project = item.project, seen.insert(project.id).inserted else { continue }
                options[project.id] = SmartSlotPreference(project: project, home: archive.home,
                                                           work: preferences.workScope)?.read()
            }
            let now = Date.now
            try input.checkTime(for: request, at: now)
            let range = try request.range(now: now)
            let feed = state.settings.enabled ? CalendarBusyFeed.query(range) : .init(status: .off)
            let result = try SmartBatchPlan(request: request, now: now, feed: feed, enabled: state.settings.enabled,
                readable: state.readable, items: items, catalog: catalog, preferences: preferences,
                dependencies: dependencies, archive: archive, includeWeekends: snapshot.weekends,
                projectOptions: options, constraintCatalog: constraints)
            try Task.checkCancellation()
            try archive.check(result.lags)
            try check()
            return result
        }
        let plan = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                        onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard live, !pendingRemote, !model.inProgress, !model.omniWrites.busy, sync.reading == nil,
              token == refresh, draft == snapshot, state == CalendarState() else { throw Problem(UI.changed) }
        try validateSource()
        if plan.usedCalendar { try model.calendarSync.checkBatchReceipts(plan.receipts) }
        var rows = [UUID: SmartBatchPlan.Row]()
        for row in plan.rows {
            guard snapshot.selected.contains(row.id), rows.updateValue(row, forKey: row.id) == nil else {
                throw PlanArchivePolicy.stale
            }
        }
        guard rows.count == snapshot.selected.count,
              input.items.allSatisfy({ !snapshot.selected.contains($0.id) || rows[$0.id]?.item == $0 })
        else { throw PlanArchivePolicy.stale }
        return Preview(plan: plan, calendar: state, draft: snapshot, rows: rows)
    }

    private func confirm() async {
        defer { confirming = false }
        let token = refresh
        do {
            guard let displayed = current else { throw Problem(UI.changed) }
            let fresh = try await search(token: token, checking: displayed)
            try Task.checkCancellation()
            guard confirming, live, token == refresh, fresh.calendar == CalendarState(),
                  !model.calendarSync.busy else { throw Problem(UI.changed) }
            try validateSource()
            let count: Int
            do {
                count = try store.commitSmartBatch(displayed.plan, refreshed: fresh.plan,
                                                   calendarRevision: model.calendarSync.receiptRevision) {
                    try input.checkTime(for: displayed.plan.request, at: .now)
                    try validateSource()
                }
            } catch {
                preview = fresh
                issue = (error as? Problem)?.message ?? UI.unavailable
                PlanArchivePolicy.log.notice("Smart batch rejected at commit")
                return
            }
            finish(UI.saved(count, kept: draft.selected.count - count))
        } catch {
            guard !Task.isCancelled else { return }
            preview = nil
            issue = (error as? Problem)?.message ?? UI.unavailable
            PlanArchivePolicy.log.warning("Smart batch confirmation rejected")
        }
    }
}
