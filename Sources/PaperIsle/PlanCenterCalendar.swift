import AppKit
import SwiftUI
import IsleCore
import IslePlanning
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
        guard let next = item.weekProgressTarget, filter.scope == .week, rendered == request, canMutatePlanner,
              dialog == nil, !importing, !writes.busy, !completing, store.issue == nil else { return }
        updateLocalStatus(item, to: next)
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
            focusItems: focusItems, runningIDs: snapshot.focusRunningIDs, candidates: snapshot.visibleRows,
            hierarchy: snapshot.hierarchy, edit: edit,
            toggleFocus: { toggleWeeklyFocus($0, weekStart: weekStart) }
        )
        return VStack(spacing: Layout.gap) {
            HStack(alignment: .top, spacing: MistLayout.gap) {
                filters(page, backlogCount: backlogItems.count, unfinishedCount: snapshot.unfinishedCount)
                if rendered == request { snapshot.loadReadout(request).indicator }
                if filter.scope == .week, focusItems.isEmpty { focusStrip.fixedSize() }
            }
            if goalsEntryVisible, filter.scope != .review, model.goals.hasPersistedArchive || goalSelection != nil {
                GoalPlannerFilterRow(goals: model.goals, selection: $goalSelection)
            }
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
            calendarSummary(snapshot, weekStart: weekStart)
            if filter.scope == .day && dayMode == PlanRequest.dayTimeline, let dayPage = snapshot.visibleDays.first,
               let data = snapshot.timeline[dayPage.date] {
                DayTimelineView(
                    date: dayPage.date, today: .now, snapshot: data,
                    allItems: store.items, carryoverItems: carryoverItems, urgentItems: urgentItems,
                    catalog: catalog,
                    settings: store.preferences.effectiveCapacity,
                    dragAccess: dragAccess, storeGeneration: store.generation,
                    edit: edit, toggle: toggle,
                    createAt: { day, clock in createTimedTask(day: day, clock: clock) },
                    commitBlock: { handleTimeBlockProposal($0) },
                    showBacklog: dayBacklogOpen && inspector.item == nil && plannerWorkWidth >= Layout.dayRailThreshold, meetingWorkspace: meetingWorkspace,
                    keyboardFocus: focusedTaskID, completion: completion, runningIDs: page.runningIDs,
                    executionPhases: page.executionPhases,
                    hierarchy: snapshot.hierarchy,
                    togglePin: toggleGridPin, suggestBlock: suggestAlternative
                )
            } else if filter.scope == .week {
                // Keep week expansion and timeline scroll positions across inspector changes.
                ScrollView(scrollsWeek ? .horizontal : []) {
                    calendarColumns(snapshot, weekStart: weekStart, backlogItems: backlogItems)
                        .frame(width: split.weekWidth).frame(maxHeight: .infinity)
                }
                .scrollIndicators(.visible, axes: .horizontal)
            } else {
                calendarColumns(snapshot, weekStart: weekStart, backlogItems: backlogItems)
            }
        }
        .environment(\.planCalendarSync, calendarSyncAction(snapshot))
        .padding(.horizontal, Layout.margin).padding(.top, Layout.stripInset(plain: plain))
    }

    @ViewBuilder
    private func calendarSummary(_ snapshot: PlanCalendarSnapshot, weekStart: Date) -> some View {
        let page = snapshot.projection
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
            WeekPlanSummary(stats: page.stats, rows: page.rows, start: weekStart, edit: edit,
                            hierarchy: snapshot.weekDetailHierarchy,
                            dayCapacities: page.dayCapacities, runningIDs: page.runningIDs, today: request.today,
                            conflicts: snapshot.weekConflicts,
                            selection: request.activeBreakdown, onSelect: selectWeekBreakdown,
                            reflect: { weekReflection = true },
                            showGoals: { weeklyGoals = true },
                            confirmation: WeekConfirmationContext(store: store, omniEnabled: model.omniEnabled, model: model))
                .disabled(entering || rendered != request)
                .padding(.bottom, compact ? .zero : max(.zero, WeekPlanStyle.sectionGap - Layout.gap))
            if goalsEntryVisible {
                CalendarGoalEntry(model: model, goalStore: model.goals, planStore: store, weekStart: weekStart) { cycleID, week in
                    goalsNav.openFromCalendar(cycleID: cycleID, week: week)
                    section = .goals
                }
                .disabled(entering || rendered != request || importing || writes.busy)
            }
        } else if filter.scope != .unscheduled {
            PlanSummary(stats: page.stats)
        }
    }

    private func selectWeekBreakdown(_ selection: WeekPlanBreakdown?) {
        guard filter.scope == .week, rendered == request else { return }
        clearFeedback()
        focusedTaskID = nil
        createdID = nil
        onlyUnfinished = false
        weekBreakdown = selection
        PlanArchivePolicy.log.debug("Week breakdown filter changed, active \(selection != nil, privacy: .public)")
    }

    private func previewBacklog(_ selection: [PlanItem], placement: Date? = nil) {
        guard viewingCalendar, backlogVisible, canMutatePlanner, rendered == request, dialog == nil, !importing,
              !writes.busy, !completing, store.issue == nil, let page = calendarPage else { return }
        perform {
            let supplement = backlogFilter == .partial
            guard placement == nil || (supplement && weekMode == PlanRequest.weekGrid),
                  !selection.isEmpty, selection.count <= SmartBatchRequest.maximumCount,
                  Set(selection.map(\.id)).count == selection.count else { throw WeekGridDrop.stale }
            let now = Date.now
            let visible = page.matching(backlogQuery)
            for item in selection {
                guard visible.contains(item) else { throw WeekGridDrop.stale }
                if supplement {
                    let current = try PlanRemainder(item: item, now: now)
                    guard page.backlogRemainders[item.id] == current, page.access.canSchedule(item),
                          WeekBacklogModel.canAppend(item, remainder: current) else { throw WeekGridDrop.stale }
                } else if !SmartBatchInput.movable(item) { throw WeekGridDrop.stale }
            }
            dialog = .smartBatch(SmartBatchInput(source: supplement ? .remainder : .backlog,
                day: filter.interval.start, version: store.generation, omniEnabled: model.omniEnabled,
                items: selection, placement: placement, now: now, hierarchy: page.backlogHierarchy))
        }
    }

    private func calendarColumns(_ snapshot: PlanCalendarSnapshot, weekStart: Date, backlogItems: [PlanItem]) -> some View {
        let grid = filter.scope == .week && weekMode == PlanRequest.weekGrid
        let defaultMinutes = store.preferences.effectiveCapacity.defaultBlockMinutes
        return TimelineView(.everyMinute) { time in
            let calendar = weekSurface(snapshot, today: time.date, weekStart: weekStart, grid: grid, backlogItems: backlogItems)
            if backlogVisible {
                let rail = WeekBacklogRail(
                    presentBatch: { previewBacklog($0) },
                    items: backlogItems, remainders: snapshot.backlogRemainders,
                    filter: $backlogFilter, query: $backlogQuery,
                    today: time.date, catalog: model.omniEnabled ? store.catalog : nil, timeIndex: snapshot.projection.timeIndex,
                    dragAccess: snapshot.access, dragSession: dragSession,
                    storeGeneration: store.generation, onDragStart: { activeDraggedItem = $0 },
                    addUnscheduled: { add(nil) }, edit: edit, close: toggleBacklogRail,
                    gridDefaultMinutes: grid ? defaultMinutes : nil, hierarchy: snapshot.backlogHierarchy
                )
                if grid || isWideForBacklog {
                    // A modal backdrop would intercept the drop, especially on small displays.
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

    @ViewBuilder
    private func weekSurface(_ snapshot: PlanCalendarSnapshot, today: Date, weekStart: Date, grid: Bool,
                             backlogItems: [PlanItem]) -> some View {
        if grid {
            let calendarVisible = includeCalendar && CalendarBusyFeed.readable && snapshot.calendar.status.showsBusy
            let rail = backlogVisible ? WeekBacklogModel.railWidth + Layout.gap : .zero
            WeekTimeGridView(
                days: snapshot.visibleDays, today: today, allItems: store.items, snapshots: snapshot.timeline,
                settings: store.preferences.effectiveCapacity, dayCapacities: snapshot.projection.dayCapacities,
                dragAccess: snapshot.access, storeGeneration: store.generation,
                availableWidth: max(.zero, split.weekWidth - rail),
                selectDay: showDayTimeline, edit: edit, toggle: toggle,
                createAt: createTimedTask, commitBlock: { handleTimeBlockProposal($0) },
                meetingWorkspace: calendarVisible && snapshot.calendar.status == .ready ? model : nil,
                calendarVisible: calendarVisible, keyboardFocus: focusedTaskID,
                catalog: model.omniEnabled ? store.catalog : nil, backlogSession: dragSession,
                backlogItems: backlogVisible ? backlogItems : [],
                backlogRemainders: backlogVisible ? snapshot.backlogRemainders : [:],
                previewRemainder: { previewBacklog([$0], placement: $1) },
                activeBacklogItem: activeDraggedItem,
                onDropFinished: { activeDraggedItem = nil }, onDropProblem: { problem = $0 },
                runningIDs: snapshot.projection.runningIDs,
                executionPhases: snapshot.projection.executionPhases,
                hierarchy: snapshot.hierarchy,
                togglePin: toggleGridPin, suggestBlock: suggestAlternative
            )
        } else {
            makeCalendar(snapshot, today: today, weekStart: weekStart)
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
            onlyUnfinished: request.onlyUnfinished, hierarchy: snapshot.hierarchy,
            mixedCustomer: filter.customer?.sources == .all,
            dayCapacities: page.dayCapacities, availabilities: page.availabilities, runningIDs: page.runningIDs,
            executionPhases: page.executionPhases,
            catalog: catalog, dragAccess: dragAccess, dragSession: dragSession,
            storeGeneration: store.generation, activeDraggedItem: activeDraggedItem,
            weeklyFocusIDs: Set(snapshot.focus.map(\.id)),
            onDragStart: { activeDraggedItem = $0 },
            onDropTask: { payload, day in handleWeekDrop(payload, targetDay: day, access: dragAccess) },
            onToggleWeeklyFocus: filter.scope == .week ? { toggleWeeklyFocus($0, weekStart: weekStart) } : nil,
            selectDayCapacity: { showDayTimeline($0) },
            quickReschedule: { item, day, reason in handleQuickReschedule(item, to: day, reason: reason) },
            changeProgress: { changeWeekProgress($0) },
            onHideHighlight: { focusedTaskID = nil; createdID = nil },
            narrowWeek: plannerWorkWidth < Layout.min.width
        )
    }
}

/// Observe the loaded archive even when the goal page has not been opened yet.
/// Match the calendar's civil week key, not a date at the other zone's midnight.
private struct CalendarGoalEntry: View {
    @ObservedObject var model: Workspace
    @ObservedObject var goalStore: GoalStore
    @ObservedObject var planStore: PlanStore
    let weekStart: Date
    let open: (UUID, Int) -> Void

    private var matching: (GoalCycle, Int)? {
        guard goalStore.hasPersistedArchive, goalStore.issue == nil else { return nil }
        let key = WeekPolicy.key(weekStart)
        let now = goalStore.clock()
        for cycle in goalStore.cycles {
            let state = cycle.effectiveStatus(at: now)
            guard state == .active || state == .scheduled,
                  let windows = try? GoalCycleCalendar.windows(for: cycle),
                  let win = windows.first(where: { !$0.isReviewWeek && $0.weekKey == key }) else { continue }
            return (cycle, win.index)
        }
        return nil
    }

    var body: some View {
        if let (cycle, week) = matching {
            WeekGoalSummaryStrip(model: model, goalStore: goalStore, planStore: planStore,
                                 cycle: cycle, weekStart: weekStart, openGoals: { open(cycle.id, week) })
        }
    }
}
