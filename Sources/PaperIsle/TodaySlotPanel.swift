import SwiftUI
import IsleCore
import OSLog

/// The popover only emits a single local schedule update. It has no path to
/// the work log, completion or an OmniFocus write.
struct TodaySlotPanel: View {
    private enum UI {
        static let width: CGFloat = 396, listHeight: CGFloat = 226, fieldWidth: CGFloat = 68
        static let moving = "移动原时段", replaces = "确认后替换原时段，保留估时和实际用时。"
        static let heading = "安排到空档", back = "返回", close = "关闭", confirm = "确认排期"
        static let checking = "正在核对任务和空档…", minutes = "本次安排（分钟）"
        static let unavailable = "该任务无法安排到此空档，请核对时长、已有排期和依赖。"
        static let inputLimit = String(PlanClock.minutesPerDay).count + 1
        static let actual = "实际用时和总估时保持不变。"
        static let local = "只调整本机排期，不写回 OmniFocus。"
        static let excluded = "未计入 Apple 日历", included = "已核对 Apple 日历"
        static let reserved = "保留已有各段", fits = "可排入剩余时长", partial = "可分段推进"
        static let defaulted = "未估时，按默认时长", duration = "本次安排"
        static let waiting = "外部任务待刷新，暂不推荐"
        static let changed = "空档或计划已变化，请关闭后重新选择。"
        static let failed = "暂时无法核实排期，未保存更改。"
        static let margin = MistLayout.interval
        static let pause: Duration = .milliseconds(200)
        static let titleLines = 2
        static func invalid(_ maximum: Int) -> String { "填写正整数，最多 \(maximum) 分钟。" }
        static func leftover(_ amount: Int) -> String { "安排后还需补排 \(PlanTimeModel.formatMinutes(amount))" }
        static func idle(_ days: Int) -> String { "\(days) 天未投入" }
        static func range(_ span: DateInterval) -> String {
            span.start.formatted(OmniTodayUI.time) + OmniTodayUI.range + span.end.formatted(OmniTodayUI.time)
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

    private struct Request: Equatable {
        let selection: UUID?
        let amount: String
        let confirming: Bool
    }

    private struct Preview {
        let request: Request
        let plan: SmartBatchPlan
        let calendar: CalendarState
        let revision: UUID
    }

    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let scope: TodaySlotPlan.Scope
    let opening: DateInterval
    let isCurrent: () -> Bool
    let finish: (UUID?) -> Void
    var preferredTask: UUID? = nil

    @UIState private var options: [TodaySlotPlan.Candidate]?
    @UIState private var selected: TodaySlotPlan.Candidate?
    @UIState private var amount = ""
    @UIState private var preview: Preview?
    @UIState private var confirming = false
    @UIState private var rejected: Request?
    @UIState private var issue: String?

    private var request: Request {
        .init(selection: selected?.id, amount: amount, confirming: confirming)
    }

    var body: some View {
        let token = request
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.heading).fontWeight(.semibold)
                Text(UI.range(opening)).monospacedDigit()
                Spacer()
                Button(UI.close) { finish(nil) }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if let selected {
                detail(selected, token: token)
            } else if let options {
                TodaySlotList(rows: options.map(entry)) { id in
                    guard let choice = options.first(where: { $0.id == id }) else { return }
                    selected = choice
                    amount = String(choice.minutes)
                }
                .frame(height: UI.listHeight)
                if scope.pending { Text(UI.waiting).foregroundStyle(Ink.secondary).font(.caption) }
            } else if issue == nil {
                Text(UI.checking)
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
        }
        .padding(UI.margin).frame(width: UI.width)
        .lineLimit(nil).disabled(confirming).interactiveDismissDisabled(confirming)
        .task(id: token) { await update(token) }
    }

    private func entry(_ choice: TodaySlotPlan.Candidate) -> TodaySlotList.Entry {
        let context = choice.priority?.title ?? choice.idleDays.map(UI.idle)
        let kind = choice.originalSlot != nil ? UI.moving :
            (choice.unreserved == nil ? UI.defaulted : (choice.partial ? UI.partial : UI.fits))
        let reason = [context, kind].compactMap { $0 }.joined(separator: OmniTodayUI.separator)
        return .init(id: choice.id, title: choice.item.title, project: choice.item.project?.fullName,
                     reason: reason, duration: PlanTimeModel.formatMinutes(choice.minutes))
    }

    @ViewBuilder private func detail(_ choice: TodaySlotPlan.Candidate, token: Request) -> some View {
        Text(verbatim: choice.item.title).font(.headline).lineLimit(UI.titleLines)
        Text(verbatim: choice.item.project?.fullName ?? choice.item.origin.label).foregroundStyle(Ink.secondary)
        if let remainder = choice.remainder { PlanRemainderSummary(remainder: remainder) }
        if let old = choice.originalSlot {
            LabeledContent(UI.moving, value: UI.range(old)).monospacedDigit()
            Text(UI.replaces).font(.caption).foregroundStyle(Ink.secondary)
        }
        if choice.canShorten {
            HStack {
                Text(UI.minutes)
                TextField(UI.minutes, text: Binding(get: { amount }, set: { amount = String($0.prefix(UI.inputLimit)) }))
                    .labelsHidden().frame(width: UI.fieldWidth)
            }
        }
        if let preview, preview.request == token, let slot = preview.plan.rows.first?.slots.first,
           let length = choice.duration(amount) {
            LabeledContent(UI.duration, value: UI.range(slot) + OmniTodayUI.separator + PlanTimeModel.formatMinutes(length))
                .monospacedDigit().foregroundStyle(Ink.accent)
            if let gap = choice.unreserved, gap > length { Text(UI.leftover(gap - length)) }
            if choice.item.scheduleParts != nil { Text(UI.reserved) }
            Text(preview.plan.usedCalendar ? UI.included : UI.excluded)
        } else if issue == nil {
            Text(UI.checking)
        }
        Text(choice.item.origin == .omniFocus ? UI.local : UI.actual).font(.caption).foregroundStyle(Ink.secondary)
        Divider()
        HStack {
            Button(UI.back) { selected = nil; amount = ""; preview = nil; issue = nil }
            Spacer()
            Button(UI.confirm) { confirming = true }
                .themedPrimary().disabled(preview?.request != token || issue != nil)
        }
    }

    private func validate(_ token: Request, calendar: CalendarState, revision: UUID) throws {
        try Task.checkCancellation()
        guard isCurrent(), request == token, scope.version == store.generation, scope.zone == .current,
              scope.enabled == model.omniEnabled, store.issue == nil, !model.inProgress,
              !model.omniWrites.busy, model.omniRefresh.reading == nil, !model.calendarSync.busy,
              selected?.item.origin != .omniFocus || (!scope.pending && !model.omniRefresh.requiresRefresh),
              model.calendarSync.receiptRevision == revision, calendar == CalendarState(),
              opening.start >= .now else { throw Problem(UI.changed) }
    }

    private func update(_ token: Request) async {
        // Returning to the preview state after a failed commit must not
        // clear the error or silently replace the preview the user accepted.
        guard request == token, !Task.isCancelled, rejected != token else { return }
        rejected = nil
        issue = nil
        let prior = token.confirming ? preview : nil
        preview = nil
        defer { if token.confirming { confirming = false } }
        do {
            let calendar = CalendarState(), revision = model.calendarSync.receiptRevision
            let choice = selected
            if token.confirming {
                guard let prior, prior.calendar == calendar, prior.revision == revision,
                      prior.request.selection == choice?.id, prior.request.amount == amount else { throw Problem(UI.changed) }
            }
            let minutes = choice?.duration(token.amount)
            if let choice, minutes == nil { throw Problem(UI.invalid(choice.minutes)) }
            if choice != nil && !token.confirming { try await Task.sleep(for: UI.pause) }
            try validate(token, calendar: calendar, revision: revision)
            let check = store.reviewRevisionCheck()
            let items = store.items, catalog = store.catalog, preferences = store.preferences
            let dependencies = store.dependencies, archive = GanttLagArchive(home: store.reportHome)
            let previous = prior?.plan
            let worker = Task.detached(priority: .userInitiated) { [scope, opening, preferredTask] in
                try Task.checkCancellation()
                try check()
                let range = PlanFilter(scope: .day, focus: opening.start).interval
                let feed = calendar.settings.enabled ? CalendarBusyFeed.query(range) : .init(status: .off)
                let snapshot = TodaySlotPlan.Snapshot(items: items, catalog: catalog, preferences: preferences,
                    dependencies: dependencies, feed: feed, includeCalendar: calendar.settings.enabled, readable: calendar.readable)
                let now = Date.now
                let result = try TodaySlotPlan(opening: opening, scope: scope, snapshot: snapshot, now: now, moving: preferredTask)
                var plan: SmartBatchPlan?
                if let choice, let minutes {
                    plan = try result.preview(choice, minutes: minutes, snapshot: snapshot,
                                              now: now, archive: archive, previous: previous)
                }
                try check()
                return (result.candidates, plan)
            }
            let (rows, plan) = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                    onCancel: { worker.cancel() })
            try validate(token, calendar: calendar, revision: revision)
            let initial = options == nil
            options = rows
            if initial, choice == nil, let preferredTask {
                guard let match = rows.first(where: { $0.item.id == preferredTask }) else {
                    issue = UI.unavailable
                    PlanArchivePolicy.log.notice("Dropped task unavailable for selected opening")
                    return
                }
                selected = match
                amount = String(match.minutes)
                return
            }
            guard let choice, let plan else { return }
            if plan.usedCalendar { try model.calendarSync.checkBatchReceipts(plan.receipts) }
            if let previous {
                _ = try store.commitSmartBatch(previous, refreshed: plan, calendarRevision: revision) {
                    try validate(token, calendar: calendar, revision: revision)
                }
                PlanArchivePolicy.log.info("Today slot saved")
                finish(choice.item.id)
            } else {
                preview = Preview(request: token, plan: plan, calendar: calendar, revision: revision)
            }
        } catch {
            guard !Task.isCancelled, request == token else { return }
            if token.confirming {
                rejected = Request(selection: token.selection, amount: token.amount, confirming: false)
            }
            issue = (error as? Problem)?.message ?? UI.failed
            PlanArchivePolicy.log.notice("Today slot rejected, confirming=\(token.confirming)")
        }
    }
}
