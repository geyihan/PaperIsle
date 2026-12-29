import SwiftUI
import IsleCore
import OSLog

enum ProgressEntryUI {
    static let resume = "接着做"
    static let record = "记录进展"
    static let next = "下一步"
    static let latest = "上次进展"
    static let saved = "进展已保存"
    static let occupied = "已有后续安排，未新增排期。"
    static let active = "当前时段尚未结束，结束后再核对剩余时间。"
    static let unavailable = "暂时无法安排下次，请在任务详情核对排期、估时和依赖。"
    static let stale = "计划或范围已更新，未新增排期。"
    static let separator = " · "

    static func label(_ item: PlanItem) -> String {
        item.latestProgress != nil || item.actualSeconds > .zero || item.status == .doing
            ? resume : record
    }

    static func hint(_ item: PlanItem) -> String? {
        guard let record = item.latestProgress else { return nil }
        return record.next.isEmpty ? latest + separator + record.summary : next + separator + record.next
    }
}

/// Only start the next presentation after the progress sheet is gone.
/// A submitted log is never replayed when scheduling fails or is cancelled.
struct ProgressFollowUp {
    enum Destination { case details, schedule, material(PlanItem) }
    let destination: Destination
    let item: PlanItem
    let version: UUID
    let section: PlanCenter.Section
}

extension PlanCenter {
    private var progressAvailable: Bool { preparingProgress == nil && canPresentProgress }

    private var canPresentProgress: Bool {
        !entering && !importing && !writes.busy && !model.inProgress &&
            !inspector.protectsInput && inspector.pending == nil && store.issue == nil &&
            dialog == nil && smartSlot == nil && pendingTimeCheck == nil
    }

    func openTodayClosing() {
        guard viewingToday, todayFilter.folderID == nil, activeCustomer == nil, progressAvailable else { return }
        clearFeedback()
        dialog = .todayClosing(PlanPolicy.calendar.startOfDay(for: .now))
    }

    /// Today has its own project, tag and search filter. Do not apply a
    /// calendar-only selection to it, or drop a selected customer on handoff.
    var progressFilter: PlanFilter {
        viewingToday ? PlanFilter(scope: .day, source: filter.source, customer: activeCustomer) : filter
    }

    private func checkProgress(_ item: PlanItem) throws {
        guard progressAvailable, store.items.contains(item),
              item.origin != .omniFocus || !sync.requiresRefresh,
              PlanProgressRequest.eligible(item, omniEnabled: model.omniEnabled, catalog: store.catalog)
        else { throw PlanArchivePolicy.stale }
        let catalog = model.omniEnabled ? store.catalog : nil
        let scope = try store.preferences.workScope.resolve(catalog: catalog)
        guard !scope.unavailable, scope.includes(item) else { throw PlanWorkScope.unavailable }
        try store.checkRevision(store.generation)
    }

    func openTaskProgress(_ item: PlanItem) {
        do {
            try checkProgress(item)
            clearFeedback()
            afterProgress = nil
            dialog = .taskProgress(PlanProgressRequest(item: item, version: store.generation))
        } catch { problem = error.localizedDescription }
    }

    /// The focus rail owns any existing unsaved time. Where today's local
    /// filters cannot travel with focus, keep the task in its current view.
    func resumeTask(_ item: PlanItem) {
        do {
            guard item.isUnfinished, afterProgress == nil else { throw PlanArchivePolicy.stale }
            guard let scope = PlanResume.focusFilter(progressFilter, today: viewingToday ? todayFilter : nil,
                                                     preferences: store.preferences) else {
                openTaskProgress(item)
                return
            }
            try checkProgress(item)
            clearFeedback()
            model.startFocusSession(item, returnFilter: scope)
            PlanWorkflow.log.debug("Requested focus for a recent task")
        } catch { problem = error.localizedDescription }
    }

    func arrangeRecentTask(_ item: PlanItem) {
        do {
            guard item.isUnfinished, afterProgress == nil else { throw PlanArchivePolicy.stale }
            try checkProgress(item)
            clearFeedback()
            let request = ProgressFollowUp(destination: .schedule, item: item,
                                           version: store.generation, section: section)
            prepareNextReservation(request, afterSaving: false)
        } catch { problem = error.localizedDescription }
    }

    func progressEditor(_ progress: PlanProgressRequest, dialogID: String) -> some View {
        let source = section
        func deferAction(_ item: PlanItem, _ destination: ProgressFollowUp.Destination) {
            guard dialog?.id == dialogID, store.items.contains(item), section == source else { return }
            afterProgress = ProgressFollowUp(destination: destination, item: item,
                                             version: store.generation, section: source)
        }
        return PlanProgressSheet(model: model, request: progress, saved: { _ in
            guard dialog?.id == dialogID else { return }
            feedback = ProgressEntryUI.saved
        }, arrange: { deferAction($0, .schedule) }, detail: { deferAction($0, .details) },
        reveal: { target in deferAction(progress.item, .material(target)) })
        .id(dialogID)
    }

    func followProgress() {
        guard let next = afterProgress else { return }
        afterProgress = nil
        guard progressAvailable, section == next.section, store.generation == next.version,
              store.items.contains(next.item) else { problem = ProgressEntryUI.stale; return }
        switch next.destination {
        case .details:
            edit(next.item)
            return
        case .material(let target):
            guard let key = target.key ?? target.materials?.first?.key,
                  next.item.documentKeys.contains(key), let entry = model.materialEntry(key),
                  model.isTaskSourceCurrent(entry) else {
                problem = PlanWorkflow.missing.localizedDescription
                return
            }
            do {
                try store.checkRevision(next.version)
                try model.revealPlan(target)
            } catch { problem = error.localizedDescription }
            return
        case .schedule:
            prepareNextReservation(next, afterSaving: true)
        }
    }

    private func prepareNextReservation(_ next: ProgressFollowUp, afterSaving: Bool) {
        let token = UUID(), now = Date.now
        let items = store.items, settings = store.preferences, enabled = model.omniEnabled
        let catalog = enabled ? store.catalog : nil
        let dependencies = store.dependencies, rules = model.planner.actions.values.rules
        let source = inspectorScope
        let scope = progressFilter
        preparingProgress = token
        Task { @MainActor in
            defer { if preparingProgress == token { preparingProgress = nil } }
            do {
                let board = try await Task.detached(priority: .userInitiated) {
                    try TaskBoardScope(items: items, catalog: catalog, version: next.version, enabled: enabled,
                                       preferences: settings, dependencies: dependencies, rules: rules,
                                       filter: scope, now: now)
                }.value
                guard preparingProgress == token else { return }
                // Keep the token through the last on-disk revision check, so
                // its failure can still be reported by the matching catch.
                guard canPresentProgress, section == next.section, source == inspectorScope,
                      next.version == store.generation, enabled == model.omniEnabled,
                      rules == model.planner.actions.values.rules, !calendarSync.busy,
                      next.item.origin != .omniFocus || !sync.requiresRefresh,
                      PlanPolicy.calendar.isDate(now, inSameDayAs: .now) else {
                    problem = ProgressEntryUI.stale
                    return
                }
                let id = next.item.reviewIdentity
                guard board.visible.contains(id), let card = board.cards[id], card.item == next.item,
                      let step = card.nextStep(now: .now, catalog: catalog, settings: settings.effectiveCapacity) else {
                    feedback = ProgressEntryUI.unavailable
                    return
                }
                // A date by itself protects the day in board shortcuts, but
                // has no time interval. After an explicit scheduling request,
                // replace this one local reservation instead of duplicating it.
                if card.allowsNextStep, !step.active, !step.nextHasTime, step.nextStart != nil,
                   card.schedule?.inherited != true,
                   GanttMove.Access(catalog: catalog, items: items).canSchedule(next.item) {
                    let input = SmartBatchInput(source: .todaySession, day: now, version: next.version,
                                                omniEnabled: enabled, items: [next.item], now: now,
                                                settings: settings.effectiveCapacity)
                    if input.exclusion(next.item) == nil {
                        try store.checkRevision(next.version)
                        dialog = .smartBatch(input)
                        return
                    }
                }
                guard card.allowsNextStep, let action = step.action, !step.active else {
                    let reason = step.active ? ProgressEntryUI.active :
                        (step.nextStart != nil && !step.needsScheduleReview ? ProgressEntryUI.occupied : ProgressEntryUI.unavailable)
                    feedback = reason
                    return
                }
                openNextReservation(card, action, next.version, afterSaving: afterSaving)
            } catch {
                guard preparingProgress == token else { return }
                PlanWorkflow.log.error("Next reservation snapshot unavailable")
                let prefix = afterSaving ? ProgressEntryUI.saved + ProgressEntryUI.separator : ""
                problem = prefix + error.localizedDescription
            }
        }
    }
}
