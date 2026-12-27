import AppKit
import SwiftUI
import IsleCore
import OSLog

extension PlanItem {
    /// Only the two unfinished local states can be changed from the week menu.
    var weekProgressTarget: PlanStatus? {
        guard origin != .omniFocus, isUnfinished else { return nil }
        return status == .todo ? .doing : .todo
    }
}

extension PlanCenter {
    private func changeWeekProgress(_ item: PlanItem) {
        guard let next = item.weekProgressTarget, filter.scope == .week, rendered == request, !entering,
              dialog == nil, !importing, !writes.busy, !completing, store.issue == nil else { return }
        perform {
            let changed = try PlanWorkflow.updating(item, status: next)
            try store.save(changed, replacing: item)
            PlanArchivePolicy.log.debug("Changed local week task progress")
        }
    }

    func calendarSyncAction(_ snapshot: PlanCalendarSnapshot) -> PlanCalendarSyncAction? {
        guard let eligibility = snapshot.calendarEligibility, let rendered, rendered == request,
              showsCalendarSync, canOpenCalendarSync else { return nil }
        let origins = rendered.calendarSyncOrigins
        return PlanCalendarSyncAction(origins: origins, catalog: origins.contains(.omniFocus) ? store.catalog : nil,
                                      eligibility: eligibility, linkedOccurrences: calendarSync.linkedOccurrences,
                                      open: { openCalendarSync($0) })
    }

    func content(_ snapshot: PlanCalendarSnapshot) -> some View {
        let page = snapshot.projection
        let catalog = model.omniEnabled ? store.catalog : nil
        let calendarVisible = includeCalendar && CalendarBusyFeed.readable && snapshot.calendar.status.showsBusy
        let meetingWorkspace = calendarVisible && snapshot.calendar.status == .ready ? model : nil
        let dragAccess = snapshot.access
        let weekStart = filter.interval.start
        let focusItems = snapshot.focus
        let backlogItems = snapshot.matching(backlogQuery)
        let carryoverItems = snapshot.carryover
        let urgentItems = snapshot.urgent
        let focusStrip = WeekFocusStrip(
            focusItems: focusItems, candidates: snapshot.visibleRows, edit: edit,
            toggleFocus: { toggleWeeklyFocus($0, weekStart: weekStart) }
        )
        return VStack(spacing: Layout.gap) {
            HStack(spacing: MistLayout.gap) {
                filters(page, backlogCount: backlogItems.count, unfinishedCount: snapshot.unfinishedCount)
                if filter.scope == .week, focusItems.isEmpty { focusStrip.fixedSize() }
            }
            .disabled(entering)
            if let warning = snapshot.calendar.status.warning {
                Label(warning, systemImage: CalendarBusyFeed.warningIcon)
                    .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
            }
            if filter.scope == .day && !carryoverItems.isEmpty {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: "sunrise.fill").foregroundStyle(PlanCalendarLayout.amber)
                    Text("昨日及更早未完 \(carryoverItems.count) 项")
                        .font(.callout.weight(.medium))
                    Spacer(minLength: .zero)
                    Button("开始早规划") { dialog = .dayMorning }
                        .buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(Ink.accent)
                }
                .padding(.horizontal, MistLayout.interval)
                .padding(.vertical, MistLayout.gap)
                .background(PlanCalendarLayout.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                .overlay {
                    RoundedRectangle(cornerRadius: ControlLayout.radius)
                        .strokeBorder(PlanCalendarLayout.amber.opacity(0.35), lineWidth: MistLayout.separator)
                        .allowsHitTesting(false)
                }
            }
            if model.omniEnabled && page.needsOmniMetaRefresh {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(Ink.accent)
                    Text("刷新 OmniFocus 以读取时长、可用性与项目顺序")
                        .font(.caption).foregroundStyle(Ink.secondary)
                    Spacer(minLength: .zero)
                    Button("刷新") { confirmSync = true }
                        .buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(Ink.accent)
                        .disabled(!sync.canStartManual || store.issue != nil)
                }
                .padding(.horizontal, MistLayout.interval)
                .padding(.vertical, MistLayout.compact)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                .overlay {
                    RoundedRectangle(cornerRadius: ControlLayout.radius)
                        .strokeBorder(Ink.edge, lineWidth: MistLayout.separator).allowsHitTesting(false)
                }
            }
            if filter.scope == .week, !focusItems.isEmpty {
                focusStrip.disabled(entering)
            }
            calendarSummary(page, weekStart: weekStart)
            if filter.scope == .day && dayMode == PlanRequest.dayTimeline, let dayPage = snapshot.visibleDays.first,
               let data = snapshot.timeline[dayPage.date] {
                DayTimelineView(
                    date: dayPage.date, today: .now, snapshot: data,
                    allItems: store.items, carryoverItems: carryoverItems, urgentItems: urgentItems,
                    catalog: catalog,
                    settings: store.preferences.effectiveCapacity,
                    dragAccess: dragAccess, storeGeneration: store.generation,
                    edit: edit, toggle: toggle,
                    focus: { startFocus($0) },
                    createAt: { day, clock in createTimedTask(day: day, clock: clock) },
                    commitBlock: { handleTimeBlockProposal($0) },
                    showBacklog: dayBacklogOpen && size.width >= 940, meetingWorkspace: meetingWorkspace,
                    keyboardFocus: focusedTaskID, completion: completion
                )
            } else if filter.scope == .week && weekMode == PlanRequest.weekGrid {
                WeekTimeGridView(
                    days: snapshot.visibleDays, today: .now, allItems: store.items,
                    snapshots: snapshot.timeline,
                    settings: store.preferences.effectiveCapacity,
                    dayCapacities: page.dayCapacities, dragAccess: dragAccess,
                    storeGeneration: store.generation, availableWidth: size.width,
                    selectDay: { showDayTimeline($0) }, edit: edit, toggle: toggle,
                    focus: { startFocus($0) },
                    createAt: { day, clock in createTimedTask(day: day, clock: clock) },
                    commitBlock: { handleTimeBlockProposal($0) },
                    meetingWorkspace: meetingWorkspace, calendarVisible: calendarVisible, keyboardFocus: focusedTaskID
                )
            } else {
                calendarColumns(snapshot, weekStart: weekStart, backlogItems: backlogItems)
            }
            if let toast = quickMoveToast {
                WeekQuickMoveToast(
                    message: toast.message,
                    canEditReason: toast.canEditReason,
                    onUndo: undoQuickMove,
                    onUpdateReason: updateQuickMoveReason,
                    onDismiss: { quickMoveToast = nil }
                )
            }
        }
        .environment(\.planCalendarSync, calendarSyncAction(snapshot))
        .padding(.horizontal, Layout.margin).padding(.top, plain ? MistLayout.verticalInset : Layout.gap)
    }

    @ViewBuilder
    private func calendarSummary(_ page: PlanProjection, weekStart: Date) -> some View {
        let collapseDay = store.preferences.collapseDaySummary != false
        if filter.scope == .day {
            if collapseDay {
                PlanDaySummaryBar(
                    stats: page.stats,
                    capacity: page.dayCapacities[PlanPolicy.calendar.startOfDay(for: filter.focus)],
                    onExpand: { setDaySummaryCollapsed(false) }
                )
            } else {
                PlanSummary(stats: page.stats, onCollapse: { setDaySummaryCollapsed(true) })
            }
        } else if filter.scope == .week {
            WeekPlanSummary(stats: page.stats, rows: page.rows, start: weekStart, edit: edit)
                .disabled(entering || rendered != request)
                .padding(.bottom, compact ? .zero : max(.zero, WeekPlanStyle.sectionGap - Layout.gap))
        } else if filter.scope != .unscheduled {
            PlanSummary(stats: page.stats)
        }
    }

    private func calendarColumns(_ snapshot: PlanCalendarSnapshot, weekStart: Date, backlogItems: [PlanItem]) -> some View {
        let page = snapshot.projection
        let catalog = model.omniEnabled ? store.catalog : nil
        let dragAccess = snapshot.access
        return TimelineView(.everyMinute) { time in
            let calendar = makeCalendar(snapshot, today: time.date, weekStart: weekStart)
            if backlogVisible {
                let rail = WeekBacklogRail(
                    items: backlogItems, filter: $backlogFilter, query: $backlogQuery,
                    today: time.date, catalog: catalog, timeIndex: page.timeIndex,
                    dragAccess: dragAccess, dragSession: dragSession,
                    storeGeneration: store.generation, onDragStart: { activeDraggedItem = $0 },
                    addUnscheduled: { add(nil) }, edit: edit, close: toggleBacklogRail
                )
                if isWideForBacklog {
                    HStack(spacing: Layout.gap) {
                        calendar
                        rail
                    }
                } else {
                    ZStack(alignment: .trailing) {
                        calendar
                        Color.black.opacity(0.12)
                            .ignoresSafeArea()
                            .onTapGesture { narrowBacklogOpen = false }
                        rail
                            .shadow(color: .black.opacity(0.16), radius: 12, x: -4, y: 0)
                    }
                }
            } else {
                calendar
            }
        }
    }

    private func makeCalendar(_ snapshot: PlanCalendarSnapshot, today: Date, weekStart: Date) -> PlanCalendarView {
        let page = snapshot.projection
        let catalog = model.omniEnabled ? store.catalog : nil
        let dragAccess = snapshot.access
        return PlanCalendarView(
            scope: filter.scope, days: snapshot.visibleDays, focus: filter.focus, today: today,
            group: group, projectLabels: page.projectLabels, selectDay: showDay, add: add, edit: edit, toggle: toggle, reveal: reveal,
            omniEnabled: model.omniEnabled, completion: completion, createdID: createdID,
            onlyUnfinished: request.onlyUnfinished,
            mixedCustomer: filter.customer?.sources == .all,
            dayCapacities: page.dayCapacities, availabilities: page.availabilities,
            catalog: catalog, dragAccess: dragAccess, dragSession: dragSession,
            storeGeneration: store.generation, activeDraggedItem: activeDraggedItem,
            weeklyFocusIDs: Set(snapshot.focus.map(\.id)),
            onDragStart: { activeDraggedItem = $0 },
            onDropTask: { payload, day in handleWeekDrop(payload, targetDay: day, access: dragAccess) },
            onToggleWeeklyFocus: filter.scope == .week ? { toggleWeeklyFocus($0, weekStart: weekStart) } : nil,
            selectDayCapacity: { showDayTimeline($0) },
            enterFocus: { startFocus($0) },
            quickReschedule: { item, day, reason in handleQuickReschedule(item, to: day, reason: reason) },
            changeProgress: { changeWeekProgress($0) }
        )
    }
}
