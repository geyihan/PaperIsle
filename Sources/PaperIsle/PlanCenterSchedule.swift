import AppKit
import SwiftUI
import IsleCore
import OSLog

/// Keep the arrow-key position after the list highlight expires, but never
/// act on an invisible row. Timelines keep their own persistent focus ring.
struct PlanKeyboardSelection {
    let index: Int?
    let target: PlanItem?

    init(rows: [PlanItem], focusedID: UUID?, highlightedID: UUID?, timeline: Bool) {
        let position = focusedID.flatMap { id in rows.firstIndex { $0.id == id } }
        index = position
        target = position.flatMap { timeline || rows[$0].id == highlightedID ? rows[$0] : nil }
    }
}

extension PlanCenter {
    func toggleBacklogRail() {
        if isWideForBacklog { backlogPreferredOpen.toggle() }
        else { narrowBacklogOpen.toggle() }
    }

    func setDaySummaryCollapsed(_ collapsed: Bool) {
        perform {
            var next = store.preferences
            next.collapseDaySummary = collapsed ? nil : false
            try store.configure(next)
        }
    }

    func showDayTimeline(_ date: Date) {
        dayMode = PlanRequest.dayTimeline
        filter.selectDay(date)
    }

    func startFocus(_ item: PlanItem) {
        model.startFocusSession(item, returnFilter: filter)
    }

    func handleQuickReschedule(_ item: PlanItem, to target: Date?, reason: String) {
        guard dialog == nil, !importing, !writes.busy, store.issue == nil else { return }
        perform {
            let token = try store.quickMove(item, to: target, reason: reason, version: store.generation)
            let dest = target.map { $0.formatted(Desktop.dateFormat) } ?? "未排期"
            quickMoveToast = (token, "已将「\(item.title)」调整至 \(dest)", item.original != nil)
        }
    }

    func handlePlannerKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard !entering, !capacityPopover, dialog == nil, quickRescheduleTarget == nil, !importing, !writes.busy,
              store.issue == nil else { return .ignored }
        if NSApp.keyWindow?.firstResponder is NSTextView { return .ignored }

        if viewingQuadrants || viewingTaskBoard { return .ignored }
        if press.modifiers == .command {
            if press.characters == "[" { shift(-1); return .handled }
            if press.characters == "]" { shift(1); return .handled }
            return .ignored
        }
        guard press.modifiers.isEmpty else { return .ignored }

        let lower = press.characters.lowercased()
        if lower == "t" {
            filter.focus = Layout.calendar.startOfDay(for: .now)
            return .handled
        }
        if lower == "n" && viewingCalendar {
            add(filter.scope == .unscheduled ? nil : filter.focus)
            return .handled
        }

        guard viewingCalendar, filter.scope != .month, rendered == request,
              let rows = calendarPage?.keyboardRows(timelineIDs: timelineTaskIDs), !rows.isEmpty else {
            if viewingCalendar && filter.scope == .day {
                if press.key == .leftArrow { shift(-1); return .handled }
                if press.key == .rightArrow { shift(1); return .handled }
            }
            return .ignored
        }

        let selection = PlanKeyboardSelection(rows: rows, focusedID: focusedTaskID,
                                              highlightedID: createdID, timeline: request.timeline)
        let currentIndex = selection.index
        let currentItem = selection.target

        switch press.key {
        case .downArrow:
            let next = currentIndex.map { min(rows.count - 1, $0 + 1) } ?? 0
            focusedTaskID = rows[next].id
            createdID = rows[next].id
            return .handled
        case .upArrow:
            let prev = currentIndex.map { max(0, $0 - 1) } ?? (rows.count - 1)
            focusedTaskID = rows[prev].id
            createdID = rows[prev].id
            return .handled
        case .leftArrow where filter.scope == .day:
            shift(-1); return .handled
        case .rightArrow where filter.scope == .day:
            shift(1); return .handled
        case .space:
            if let item = currentItem { toggle(item); return .handled }
            if currentIndex != nil { return .handled }
        case .return:
            if let item = currentItem { edit(item); return .handled }
        default:
            break
        }

        if lower == "r", let item = currentItem, item.isUnfinished {
            quickRescheduleTarget = item
            return .handled
        }
        if lower == "f", let item = currentItem, !item.missing {
            if filter.scope == .day && item.isUnfinished {
                startFocus(item)
                return .handled
            } else if filter.scope == .week && item.status.countsAsWork {
                toggleWeeklyFocus(item, weekStart: filter.interval.start)
                return .handled
            }
        }
        return .ignored
    }

    func createTimedTask(day: Date, clock: PlanClock?) {
        if let clock {
            let seed = PlanItem(title: "", planned: PlanPolicy.calendar.startOfDay(for: day), plannedClock: clock)
            dialog = .editor(seed, nil)
        } else {
            add(day)
        }
    }

    func handleTimeBlockProposal(_ proposal: DayTimelineTimeProposal) {
        guard dialog == nil, !importing, !writes.busy, store.issue == nil else { return }
        if includeCalendar, let clock = proposal.targetClock {
            let minutes = proposal.targetEstimatedMinutes ??
                PlanTimeModel.effectiveEstimatedMinutes(for: proposal.item, catalog: store.catalog) ??
                store.preferences.effectiveCapacity.defaultBlockMinutes
            guard let interval = try? MeetingSchedule.interval(day: proposal.targetDay, clock: clock, minutes: minutes)
            else { problem = PlanPolicy.invalid.message; return }
            let notice: String?
            if rendered == request, CalendarBusyFeed.readable, let feed = calendarPage?.calendar,
               interval.start >= filter.interval.start, interval.end <= filter.interval.end {
                notice = MeetingSchedule.notice(for: interval, feed: feed)
            } else { notice = MeetingSchedule.unknown }
            if let notice {
                meetingConfirmation = .init(proposal: proposal, notice: notice, request: request)
                return
            }
        }
        applyTimeProposal(proposal)
    }

    func applyTimeProposal(_ proposal: DayTimelineTimeProposal) {
        guard dialog == nil, !importing, !writes.busy, store.issue == nil,
              proposal.version == store.generation else { problem = PlanArchivePolicy.stale.message; return }
        if proposal.item.origin == .omniFocus {
            dialog = .dayOmniTime(proposal)
        } else {
            commitLocalTimeBlock(proposal)
        }
    }

    func commitLocalTimeBlock(_ proposal: DayTimelineTimeProposal) {
        perform {
            let reason = proposal.item.planned.map({ PlanPolicy.calendar.isDate($0, inSameDayAs: proposal.targetDay) }) == true
                ? "" : "时间轴排程"
            let token = try store.updateTimeBlock(
                proposal.item, day: proposal.targetDay, clock: proposal.targetClock,
                estimatedMinutes: proposal.targetEstimatedMinutes, reason: reason,
                version: proposal.version
            )
            let timeText = proposal.targetClock.map { " \($0.label)" } ?? "（未定时刻）"
            let msg = "已更新「\(proposal.item.title)」至 \(proposal.targetDay.formatted(Desktop.dateFormat))\(timeText)"
            quickMoveToast = (token, msg, false)
        }
    }

    func openRemoteTimeBlock(_ proposal: DayTimelineTimeProposal, syncDuration: Bool) {
        perform {
            guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
            guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            guard !importing, !writes.busy else { throw OmniWritePolicy.busy }
            try store.checkRevision(proposal.version)
            let targetInstant: Date
            if let clock = proposal.targetClock {
                guard let resolved = clock.exactDate(on: proposal.targetDay) else {
                    throw Problem("无法在该日期唯一确定此计划时刻（夏令时跳变或折返），请改选其他时刻。")
                }
                if let due = proposal.item.due, resolved > due { throw PlanDeadline.exceeded }
                targetInstant = resolved
            } else {
                targetInstant = PlanPolicy.calendar.startOfDay(for: proposal.targetDay)
            }
            let work = try store.preferences.workScope.resolve(catalog: store.catalog)
            var draft = try OmniEditDraft(target: .edit(proposal.item), catalog: store.catalog,
                                          items: store.items, version: proposal.version, work: work)
            draft.values.planned = targetInstant
            if syncDuration, let minutes = proposal.targetEstimatedMinutes {
                draft.values.estimatedMinutes = minutes
            }
            dialog = .omni(draft)
        }
    }

    func toggleWeeklyFocus(_ item: PlanItem, weekStart: Date) {
        perform {
            let added = try store.toggleWeeklyFocus(item.id, weekStart: weekStart)
            feedback = added ? "已设为本周重点。" : "已取消本周重点。"
        }
    }

    func handleWeekDrop(_ payload: PlanDragPayload, targetDay: Date, access: GanttMove.Access) {
        activeDraggedItem = nil
        guard dialog == nil, !importing, !writes.busy, store.issue == nil else { return }
        perform {
            guard let proposal = try WeekDragProposal.validate(
                payload: payload, targetDay: targetDay, items: store.items,
                currentGeneration: store.generation, access: access
            ) else { return }
            if proposal.item.origin == .omniFocus {
                dialog = .weekOmniMove(proposal)
            } else {
                commitQuickMove(proposal, reason: proposal.defaultReason)
            }
        }
    }

    func commitQuickMove(_ proposal: WeekDragProposal, reason: String) {
        perform {
            let token = try store.quickMove(proposal.item, to: proposal.targetDay, reason: reason, version: proposal.version)
            let canEdit = proposal.item.original != nil
            quickMoveToast = (token, "已将「\(proposal.item.title)」移至 \(proposal.targetDay.formatted(Desktop.dateFormat))", canEdit)
        }
    }

    func undoQuickMove() {
        guard let toast = quickMoveToast else { return }
        perform {
            try store.undoQuickMove(toast.token)
            quickMoveToast = nil
            feedback = "已撤销排期移动。"
        }
    }

    func updateQuickMoveReason(_ reason: String) {
        guard let toast = quickMoveToast else { return }
        perform {
            let updated = try store.updateQuickMoveReason(toast.token, reason: reason)
            quickMoveToast = (updated, toast.message, toast.canEditReason)
            feedback = "已更新改期原因。"
        }
    }

    func openRemoteWeekMove(_ proposal: WeekDragProposal) {
        perform {
            guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
            guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            guard !importing, !writes.busy else { throw OmniWritePolicy.busy }
            if proposal.item.planned != nil {
                let change = try GanttMove(item: proposal.item, target: proposal.targetDay,
                                           version: proposal.version, store: store)
                let draft = try change.remoteDraft(day: proposal.targetDay, store: store)
                dialog = .omni(draft)
            } else {
                try store.checkRevision(proposal.version)
                let work = try store.preferences.workScope.resolve(catalog: store.catalog)
                var draft = try OmniEditDraft(target: .edit(proposal.item), catalog: store.catalog,
                                              items: store.items, version: proposal.version, work: work)
                draft.values.planned = proposal.targetDay
                dialog = .omni(draft)
            }
        }
    }
}
