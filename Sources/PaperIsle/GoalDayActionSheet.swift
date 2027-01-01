import SwiftUI
import IsleCore
import IslePlanning
import OSLog

/// Never retain the body or title of a task in a presentation request.
struct GoalDayRequest: Identifiable, Sendable {
    let id = UUID()
    let zone = TimeZone.current
    let commitmentID: UUID
    let planRevision: UUID
    let goalRevision: UUID
    let mounted: Set<UUID>
    let omniEnabled: Bool
    let interruption: Bool
}

/// This calculation cannot edit a task. Reuse the planner's civil-day budget,
/// occupied groups and clock intervals. An unsplit move releases its old block
/// only for this simulation. A split always retains all of its original parts.
enum GoalDayAvailability {
    static func preview(item: PlanItem, commitment: GoalWeekCommitment, now: Date,
                        version: UUID, items: [PlanItem], visibleIDs: Set<UUID>,
                        catalog: OmniCatalog?, preferences: PlanPreferences,
                        dependencies: [PlanDependency], feed: CalendarBusyFeed.Result,
                        omniEnabled: Bool, calendarEnabled: Bool,
                        readable: Bool) throws -> GoalExecutionHelper.InterruptionPreview {
        guard visibleIDs.contains(item.id), item.reviewIdentity == commitment.reviewIdentity,
              item.origin != .omniFocus || omniEnabled, !item.missing, item.isUnfinished,
              commitment.remoteID == nil || commitment.remoteID == item.remoteID,
              GoalStore.sourceOrigin(for: item.origin) == commitment.origin,
              commitment.effectiveStart <= now, now < commitment.effectiveEnd else {
            throw PlanArchivePolicy.stale
        }
        try Task.checkCancellation()
        let directory = omniEnabled ? catalog : nil
        let settings = preferences.effectiveCapacity
        let work = try PlanRemainder(item: item, now: now, catalog: directory, settings: settings)
        let split = item.scheduleParts != nil
        guard let needed = split ? work.gapMinutes : work.remainingMinutes, needed > .zero,
              !work.active else { throw PlanPolicy.invalid }
        let range = DateInterval(start: PlanPolicy.calendar.startOfDay(for: now), end: commitment.effectiveEnd)
        let board = try TaskBoardScope(items: items, catalog: directory, version: version,
                                       enabled: omniEnabled, preferences: preferences,
                                       dependencies: dependencies, now: now)
        guard let card = board.cards[item.reviewIdentity], card.item == item,
              card.action == .ready else { throw SmartSlotPlan.Rule.dependency }
        let limits = try GanttDateBounds.Index(timeBlocks: items, catalog: directory).resolve(item)
        let window = try SmartSlotPlan.limits(SmartSlotRequest(item: item, day: now, version: version),
                                               range: range, bounds: limits, now: now)
        let held = try board.occupiedTasks(excluding: split || item.hasSchedulePin ? nil : item.id, items: items,
                                           catalog: directory, preferences: preferences)
        let plan = try GanttSlotPlan(range: range, now: now, settings: settings, feed: feed,
                                     enabled: calendarEnabled, readable: readable,
                                     scheduled: held, catalog: directory, meetingBudget: .civilDay,
                                     extendingTaskID: split ? item.id : nil)
        // Never join disjoint openings into one continuous reservation.
        let available = plan.days.reduce(Int.zero) { longest, day in
            let gap = day.gaps.reduce(Int.zero) { best, block in
                let duration = min(block.end, window.end).timeIntervalSince(max(block.start, window.start))
                return max(best, Int(max(.zero, duration) / GanttSlotPlan.secondsPerMinute))
            }
            return max(longest, min(gap, day.availableMinutes))
        }
        let other = held.filter { task in
            guard visibleIDs.contains(task.id), task.isUnfinished, !task.missing,
                  let day = task.planned, day < range.end,
                  day >= PlanPolicy.calendar.startOfDay(for: now),
                  board.cards[task.reviewIdentity]?.action == .ready else { return false }
            if task.hasSchedulePin { return true }
            guard task.scheduleParts == nil, task.localRepeat == nil, task.actualSeconds == .zero,
                  !GanttScheduleSpan.isMilestone(task, settings: settings) else { return false }
            guard let work = try? PlanRemainder(item: task, now: now, catalog: directory,
                                                 settings: settings) else { return false }
            return !work.active && (task.plannedClock == nil || work.futureMinutes > .zero)
        }
        return GoalExecutionHelper.previewInterruption(commitment: commitment, affectedTask: item,
            requiredMinutes: needed, remainingAvailableMinutes: available, otherTasksInWeek: other)
    }
}

struct GoalDayActionSheet: View {
    private enum UI {
        static let title = "插单影响预览"
        static let loading = "正在核对本周的计划和忙碌时段…"
        static let current = "已核对 Apple 日历"
        static let local = "仅核对纸屿排期"
        static let preserved = "预览不会移动任务。时段变更须再次确认，超过本周的安排不计入本周兑现。"
        static let confirm = "确认转入下周候选"
        static let next = "下周只增加候选，不改动本周承诺、原任务或固定时段。"
        static let width: CGFloat = 510
        static let height: CGFloat = 440
        static func summary(_ plan: GoalExecutionHelper.InterruptionPreview) -> String {
            "需要 \(plan.requiredMinutes) 分钟 · 本周最长连续空档 \(plan.remainingAvailableMinutes) 分钟 · 缺口 \(plan.shortfallMinutes) 分钟"
        }
        static func pinned(_ count: Int) -> String { "保留 \(count) 项固定安排" }
    }

    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var goals: GoalStore
    let request: GoalDayRequest
    @Environment(\.dismiss) private var dismiss
    @UIState private var preview: GoalExecutionHelper.InterruptionPreview?
    @UIState private var batch: SmartBatchInput?
    @UIState private var checking = UUID()
    @UIState private var message: String?
    @UIState private var confirmNext = false

    private var current: GoalDayRow? {
        guard request.planRevision == store.generation, request.goalRevision == goals.generation,
              request.omniEnabled == model.omniEnabled, request.zone == .current,
              Set(model.shelves.map(\.id)) == request.mounted else { return nil }
        return GoalDayRow.current(model: model, store: store, today: goals.clock(), goals: goals)
            .first { $0.id == request.commitmentID }
    }

    var body: some View {
        Group {
            if let row = current {
                if let batch {
                    SmartBatchPanel(model: model, store: store, input: batch, validateSource: {
                        guard current != nil, let chosen = batch.items.first,
                              GoalTaskAccess.visibleItems(model: model, store: store).contains(chosen)
                        else { throw PlanArchivePolicy.stale }
                    }, cancel: { dismiss() }, finish: { _ in dismiss() })
                } else {
                    options(row)
                }
            } else {
                VStack(spacing: MistLayout.interval) {
                    Text(PlanArchivePolicy.stale.message)
                    cancel
                }.padding(PlannerLayout.margin)
            }
        }
        .mistSheet().foregroundStyle(Ink.primary)
        .task(id: checking) {
            if batch == nil, let row = current {
                if request.interruption { await load(row, token: checking) }
                else { arrange(row.item, source: .evening) }
            }
        }
        .onReceive(CalendarBusyFeed.changes) { _ in
            if batch == nil {
                preview = nil
                message = nil
                checking = UUID()
            }
        }
    }

    private var cancel: some View {
        Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
    }

    private func options(_ row: GoalDayRow) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(UI.title).font(.headline)
            Text(verbatim: row.item.title).font(.title3.weight(.medium)).lineLimit(2)
            Text(verbatim: row.goal.title + PlanCalendarLayout.separator + row.commitment.condition.label)
                .font(.caption).foregroundStyle(Ink.secondary)
            if let message {
                Text(verbatim: message).foregroundStyle(PlanCalendarLayout.amber)
            } else if let preview {
                Text(UI.summary(preview)).monospacedDigit().fontWeight(.medium)
                Text(CalendarBusyFeed.enabled ? UI.current : UI.local)
                    .font(.caption).foregroundStyle(Ink.secondary)
                if !preview.protectedPinnedTaskIDs.isEmpty {
                    Text(UI.pinned(preview.protectedPinnedTaskIDs.count)).font(.caption)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: MistLayout.gap) {
                        ForEach(preview.options) { option in
                            switch option.kind {
                            case .findContinuousSlot:
                                Button(option.title) {
                                    arrange(row.item, source: row.decision.exclusion == nil ? .evening : .backlog)
                                }
                                .disabled(row.item.schedulePinned == true || row.remaining.active ||
                                          (row.decision.exclusion != nil && (row.item.scheduleParts != nil ||
                                                                           row.item.actualSeconds > .zero)))
                            case .moveFlexibleTask:
                                let ids = Set(preview.movableFlexibleTaskIDs)
                                let flexible = GoalTaskAccess.visibleItems(model: model, store: store)
                                    .filter { ids.contains($0.id) && !$0.hasSchedulePin }
                                Menu(option.title) {
                                    ForEach(flexible) { task in
                                        Button(task.title) { arrange(task, source: .backlog) }
                                    }
                                }.disabled(flexible.isEmpty)
                            case .keepRisk:
                                Button(option.title) { dismiss() }
                            case .moveToNextWeekCandidate:
                                if row.week.index < row.cycle.executionWeeks {
                                    Button(option.title) { confirmNext = true }
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(UI.preserved).font(.caption).foregroundStyle(Ink.secondary)
            } else {
                ProgressView(UI.loading)
            }
            Spacer(minLength: .zero)
            HStack {
                Spacer()
                cancel
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: UI.width, height: UI.height, alignment: .topLeading)
        .alert(UI.confirm, isPresented: $confirmNext) {
            Button(PlannerLayout.cancel, role: .cancel) {}
            Button(UI.confirm) { addCandidate() }
        } message: { Text(UI.next) }
    }

    private func arrange(_ task: PlanItem, source: SmartBatchInput.Source) {
        guard current != nil, GoalTaskAccess.visibleItems(model: model, store: store).contains(task),
              task.schedulePinned != true else { message = PlanArchivePolicy.stale.message; return }
        let now = goals.clock()
        batch = SmartBatchInput(source: source, day: now, version: request.planRevision,
                                omniEnabled: model.omniEnabled, items: [task], now: now,
                                settings: store.preferences.effectiveCapacity, catalog: store.catalog)
    }

    private func addCandidate() {
        do {
            guard let row = current, row.week.index < row.cycle.executionWeeks else { throw PlanArchivePolicy.stale }
            try store.checkRevision(request.planRevision)
            let next = row.week.index + 1
            if let link = goals.links(for: row.cycle.id).first(where: {
                $0.goalID == row.goal.id && $0.reviewIdentity == row.item.reviewIdentity &&
                $0.origin == row.commitment.origin
            }) {
                try goals.setCandidateWeek(linkID: link.id, weekIndex: next, expectedRevision: request.goalRevision)
            } else {
                _ = try goals.linkTask(row.item, toGoal: row.goal.id, isPrimary: false,
                                       candidateWeekIndex: next, expectedRevision: request.goalRevision)
            }
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }

    private func load(_ row: GoalDayRow, token: UUID) async {
        let now = goals.clock()
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = model.omniEnabled ? store.catalog : nil
        let visible = Set(GoalTaskAccess.visibleItems(model: model, store: store).map(\.id))
        let configuration = CalendarBusyFeed.settings()
        let readable = CalendarBusyFeed.readable
        let check = store.reviewRevisionCheck()
        let worker = Task.detached(priority: .userInitiated) { [request] in
            try Task.checkCancellation()
            try check()
            guard row.commitment.effectiveEnd > now else { throw PlanArchivePolicy.stale }
            let range = DateInterval(start: PlanPolicy.calendar.startOfDay(for: now), end: row.commitment.effectiveEnd)
            let feed = configuration.enabled ? CalendarBusyFeed.query(range) : .init(status: .off)
            guard !configuration.enabled || (readable && feed.status == .ready) else {
                throw Problem(feed.status.warning ?? MeetingSchedule.unknown)
            }
            return try GoalDayAvailability.preview(item: row.item, commitment: row.commitment, now: now,
                version: request.planRevision, items: items, visibleIDs: visible, catalog: catalog,
                preferences: preferences, dependencies: dependencies, feed: feed, omniEnabled: request.omniEnabled,
                calendarEnabled: configuration.enabled, readable: readable)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard token == checking, current != nil, CalendarBusyFeed.settings() == configuration,
                  !configuration.enabled || CalendarBusyFeed.readable == readable else { throw PlanArchivePolicy.stale }
            preview = result
        } catch {
            guard token == checking, !Task.isCancelled else { return }
            PlanWorkflow.log.notice("Goal interruption preview unavailable")
            message = error.localizedDescription
        }
    }
}
