import AppKit
import SwiftUI
import IsleCore
import OSLog

extension PlanCenter {
    func content(_ snapshot: PlanCalendarSnapshot) -> some View {
        let page = snapshot.projection
        let catalog = model.omniEnabled ? store.catalog : nil
        let dragAccess = snapshot.access
        let weekStart = filter.interval.start
        let focusItems = snapshot.focus
        let backlogItems = snapshot.matching(backlogQuery)
        let carryoverItems = snapshot.carryover
        let urgentItems = snapshot.urgent
        let collapseDay = store.preferences.collapseDaySummary != false
        return VStack(spacing: Layout.gap) {
            filters(page, backlogCount: backlogItems.count).disabled(entering)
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
            if filter.scope == .week {
                WeekFocusStrip(
                    focusItems: focusItems,
                    candidates: page.rows,
                    edit: edit,
                    toggleFocus: { toggleWeeklyFocus($0, weekStart: weekStart) }
                )
                .disabled(entering)
            }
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
            } else if filter.scope != .unscheduled {
                PlanSummary(stats: page.stats)
            }
            if filter.scope == .day && dayMode == PlanRequest.dayTimeline, let dayPage = page.days.first,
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
                    showBacklog: dayBacklogOpen && size.width >= 940, meetingWorkspace: model
                )
            } else if filter.scope == .week && weekMode == PlanRequest.weekGrid {
                WeekTimeGridView(
                    days: page.days, today: .now, allItems: store.items,
                    snapshots: snapshot.timeline,
                    settings: store.preferences.effectiveCapacity,
                    dayCapacities: page.dayCapacities, dragAccess: dragAccess,
                    storeGeneration: store.generation, availableWidth: size.width,
                    selectDay: { showDayTimeline($0) }, edit: edit, toggle: toggle,
                    focus: { startFocus($0) },
                    createAt: { day, clock in createTimedTask(day: day, clock: clock) },
                    commitBlock: { handleTimeBlockProposal($0) }
                )
            } else {
                TimelineView(.everyMinute) { time in
                    let calendar = PlanCalendarView(
                        scope: filter.scope, days: page.days, focus: filter.focus, today: time.date,
                        group: group, projectLabels: page.projectLabels, selectDay: showDay, add: add, edit: edit, toggle: toggle, reveal: reveal,
                        omniEnabled: model.omniEnabled, completion: completion, createdID: createdID,
                        mixedCustomer: filter.customer?.sources == .all,
                        dayCapacities: page.dayCapacities, availabilities: page.availabilities,
                        catalog: catalog, dragAccess: dragAccess, dragSession: dragSession,
                        storeGeneration: store.generation, activeDraggedItem: activeDraggedItem,
                        weeklyFocusIDs: Set(focusItems.map(\.id)),
                        onDragStart: { activeDraggedItem = $0 },
                        onDropTask: { payload, day in handleWeekDrop(payload, targetDay: day, access: dragAccess) },
                        onToggleWeeklyFocus: filter.scope == .week ? { toggleWeeklyFocus($0, weekStart: weekStart) } : nil,
                        selectDayCapacity: { showDayTimeline($0) },
                        enterFocus: { startFocus($0) },
                        quickReschedule: { item, day, reason in handleQuickReschedule(item, to: day, reason: reason) }
                    )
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
        .padding(.horizontal, Layout.margin).padding(.top, plain ? MistLayout.verticalInset : Layout.gap)
    }
}
