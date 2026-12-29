import SwiftUI
import IsleCore
import OSLog

struct TodayQuickTaskPanel: View {
    private enum UI {
        static let heading = "新建本地任务", minutes = "分钟", save = "创建并排期", cancel = "取消"
        static let width: CGFloat = 346, amountWidth: CGFloat = 64
        static let local = "沿用当前项目与标签，只保存到纸屿。"
        static let excluded = "当前来源筛选会隐藏新建的本地任务。"
        static let failed = "核对空档失败，未保存任务。"
        static let duration = "本次时长", begin = "开始时刻"
        static func limit(_ maximum: Int) -> String { "本次最多可排 \(maximum) 分钟。" }
    }
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let scope: TodaySlotPlan.Scope
    let opening: DateInterval
    let maximum: Int
    let isCurrent: () -> Bool
    let finish: (UUID?) -> Void
    @UIState private var title = ""
    @UIState private var start: Date?
    @UIState private var amount = ""
    @UIState private var saving = false
    @UIState private var issue: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(UI.heading).font(.headline)
            TextField(TodayQuickTask.Rule.title, text: $title).focused($focused)
            HStack {
                DatePicker(UI.begin, selection: Binding(get: { start ?? opening.start }, set: { start = $0 }),
                           in: opening.start...opening.end, displayedComponents: .hourAndMinute)
                    .labelsHidden().accessibilityLabel(UI.begin)
                if let draft = try? draft() {
                    Text(OmniTodayUI.range + draft.interval.end.formatted(OmniTodayUI.time)).monospacedDigit()
                }
                Spacer()
                TextField(UI.duration, text: $amount).labelsHidden().frame(width: UI.amountWidth)
                Text(UI.minutes)
            }
            Text(UI.limit(maximum)).font(.caption).foregroundStyle(Ink.secondary)
            Text(scope.origin == nil || scope.origin == .local ? UI.local : UI.excluded)
                .font(.caption).foregroundStyle(Ink.secondary)
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            HStack {
                Button(UI.cancel) { finish(nil) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(UI.save) { saving = true }.themedPrimary().keyboardShortcut(.defaultAction)
            }
        }
        .lineLimit(nil).padding(PlannerLayout.margin).frame(width: UI.width)
        .disabled(saving).interactiveDismissDisabled(saving)
        .onAppear {
            amount = String(min(maximum, store.preferences.effectiveCapacity.defaultBlockMinutes))
            focused = true
        }
        .task(id: saving) { if saving { await save() } }
    }

    private func draft() throws -> TodayQuickTask {
        let instant = start ?? opening.start
        guard instant >= opening.start, instant < opening.end else { throw TodayQuickTask.Rule.duration }
        let value = try TodayQuickTask(title: title, amount: amount, opening: .init(start: instant, end: opening.end),
                                       scope: scope, now: .now)
        guard value.minutes <= maximum else { throw Problem(UI.limit(maximum)) }
        return value
    }

    private func save() async {
        defer { saving = false }
        do {
            let proposal = try draft()
            let settings = CalendarBusyFeed.settings()
            let mirror = CalendarMirrorIndex.current.revision
            let receipt = model.calendarSync.receiptRevision
            func validate() throws {
                try Task.checkCancellation()
                guard isCurrent(), store === model.plans, scope.version == store.generation, store.issue == nil,
                      scope.zone == .current, scope.enabled == model.omniEnabled,
                      !model.inProgress, !model.omniWrites.busy, model.omniRefresh.reading == nil,
                      !model.calendarSync.busy, receipt == model.calendarSync.receiptRevision,
                      settings == CalendarBusyFeed.settings(), !settings.enabled ||
                        (CalendarBusyFeed.readable && mirror == CalendarMirrorIndex.current.revision),
                      proposal.interval.start >= .now else { throw TodayQuickTask.Rule.stale }
            }
            try validate()
            let check = store.reviewRevisionCheck()
            let calendar = CalendarSyncStore(home: store.reportHome)
            let items = store.items, preferences = store.preferences, catalog = store.catalog, dependencies = store.dependencies
            let worker = Task.detached(priority: .userInitiated) {
                try check()
                let receipts = settings.enabled ? try calendar.read() : nil
                let day = PlanFilter(scope: .day, focus: proposal.interval.start).interval
                let feed = settings.enabled ? CalendarBusyFeed.query(day) : .init(status: .off)
                let item = try proposal.prepare(.init(items: items, catalog: catalog, preferences: preferences,
                    dependencies: dependencies, feed: feed, includeCalendar: settings.enabled,
                    readable: settings.enabled && CalendarBusyFeed.readable), now: .now)
                try check()
                return (item, receipts)
            }
            let (item, receipts) = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                         onCancel: { worker.cancel() })
            try validate()
            if let receipts {
                try model.calendarSync.checkBatchReceipts(receipts)
                try calendar.withExclusiveSync {
                    try store.save(item, replacing: nil) {
                        try calendar.check(receipts)
                        try validate()
                    }
                }
            } else {
                try store.save(item, replacing: nil, verifyBeforeCommit: validate)
            }
            PlanArchivePolicy.log.info("Created local task in a revalidated Today opening")
            finish(item.id)
        } catch is CancellationError {
            return
        } catch {
            issue = (error as? Problem)?.message ?? UI.failed
            PlanArchivePolicy.log.notice("Rejected invalid or stale Today task creation")
        }
    }
}
