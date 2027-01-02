import AppKit
import SwiftUI
import IsleCore
import OSLog

struct PlanCenter: View {
    enum Section { case calendar, gantt, projects, today, quadrants, taskBoard, goals }
    typealias Layout = PlannerLayout
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let seed: PlanItem?
    let size: CGSize
    @Environment(\.dismiss) var dismiss
    @Environment(\.paperStyle) private var paperStyle
    @UIState var filter: PlanFilter
    @UIState var calendarPage: PlanCalendarSnapshot?
    var result: PlanProjection? { calendarPage?.projection }
    @UIState var rendered: PlanRequest?
    @UIState var dialog: PlanDialog?
    @UIState var afterProgress: ProgressFollowUp?
    @UIState var preparingProgress: UUID?
    @UIState var materialHint: (stamp: MaterialReviewStamp, count: Int)?
    @UIState var inlineEntry: InlineTaskEntry?
    @UIState var inlinePreparation: UUID?
    var inlineDraftContext: InlineDraftContext {
        let surface: InlineDraftContext.Surface? = switch section {
        case .calendar: .calendar
        case .projects: .projects
        case .today: .today
        case .quadrants: .quadrants
        case .taskBoard: .taskBoard
        case .gantt, .goals: nil
        }
        if let entry = inlineEntry {
            return .init(requestID: entry.id, phase: entry.busy ? .saving : .editing,
                         surface: surface, anchor: entry.anchor)
        }
        if let requestID = inlinePreparation {
            return .init(requestID: requestID, phase: .preparing, surface: surface, anchor: nil)
        }
        return .idle
    }
    var entering: Bool { inlineDraftContext.isActive }
    var canMutatePlanner: Bool { inlineDraftContext.permits(.mutate) }
    var supportsInline: Bool {
        viewingProjects || viewingToday || viewingQuadrants || viewingTaskBoard || (viewingCalendar && request.supportsInline)
    }
    var inlineAccess: InlineTaskAccess? {
        inlineEntry.map { entry in
            InlineTaskAccess(entry: entry, submit: { submitInline($0, $1) }, cancel: { cancelInline($0) })
        }
    }
    @UIState var workUndo: PlanWorkScope.Undo?
    @UIState var pendingFolder: (input: PlanWorkScope.Input, folder: OmniCatalog.Folder)?
    @UIState private var ganttZoom = GanttZoom.day
    @UIState private var ganttSelection = GanttSelection()
    @AppStorage(GanttVisibility.storageKey) var ganttHidden = ""
    @UIState var reportDraft: ReportTransfer?
    @UIState var openedSeed = false
    @UIState private var awaitItem: PlanItem?
    @UIState var problem: String?
    @UIState var feedback: String?
    @UIState var associationFailed = false
    @UIState var confirmSync = false
    @UIState var pendingClear: PlanStore.RemoteCleanup?
    var confirmClear: Bool { pendingClear != nil }
    @UIState var pendingRegroup: GanttRegroup?
    @UIState var meetingConfirmation: MeetingSchedule.Confirmation?
    @ObservedObject var sync: OmniRefreshController
    @ObservedObject var writes: OmniWriteback
    @ObservedObject var calendarSync: CalendarSyncController
    let completionWriter: OmniTaskWriter
    let completionReader: OmniPlanReader
    var completing: Bool { writes.pendingCompletion != nil }
    var completion: OmniCompletionAccess {
        OmniCompletionAccess(enabled: model.omniEnabled, catalog: store.catalog,
                             pending: writes.pendingCompletion, requiresRefresh: sync.requiresRefresh, items: store.items)
    }
    var importing: Bool { sync.reading != nil }
    let embedded: Bool
    /// Explicit navigation requests and companion jumps own the initial section.
    /// Persisted section state is used only for ordinary planner launches.
    let restoresPageState: Bool
    @UIState var sheetSection: Section
    // The sidebar and toolbar drive the same section. Do not recreate the
    // planner or run its close/refresh lifecycle for an in-place change.
    var section: Section {
        get { embedded ? (model.plannerHomeSection ?? sheetSection) : sheetSection }
        nonmutating set {
            if embedded {
                if model.showingPlannerHome { model.planner.homeSection = newValue }
            } else { sheetSection = newValue }
        }
    }
    @UIState var todayFilter = OmniTodayIndex.Filter()
    @UIState var todayScope = OmniTodayScope.all
    @AppStorage(PlanCreationUI.showOriginsKey) var showOrigins = false
    @UIState var createdID: UUID?
    @UIState var ganttAnchor = GanttScrollAnchor()
    @UIState var createdToday: UUID?
    @UIState var revealTask: UUID?
    @UIState var projectEntry: String?
    @UIState private var companionStart: CompanionNavigation?
    @UIState var initialProjectID: String?
    @UIState var quickRoutine: QuickOpenNavigation?
    @UIState var projectSources = CustomerSources.omni
    @AppStorage("PaperIsle.week.backlogOpen") var backlogPreferredOpen = true
    @AppStorage("PaperIsle.day.mode") var dayMode = "list"
    @AppStorage("PaperIsle.day.backlogOpen") var dayBacklogOpen = true
    @AppStorage("PaperIsle.week.mode") var weekMode = "columns"
    @UIState var narrowBacklogOpen = false
    @UIState var backlogFilter: WeekBacklogModel.Filter = .unscheduled
    @UIState var backlogQuery = ""
    @UIState var onlyUnfinished = false
    @UIState var weekBreakdown: WeekPlanBreakdown?
    @UIState var weekReflection = false
    @UIState var weeklyGoals = false
    @UIState var smartSlot: SmartSlotRequest?
    @UIState var pendingTimeCheck: PlannerTimeCheck?
    @StateObject var inspector = PlanTaskInspectorState()
    @UIState var capacityPopover = false
    @UIState var calendarFirst = false
    @AppStorage(CalendarBusyFeed.preference) var includeCalendar = false
    @UIState var calendarRevision = UUID()
    @UIState private var calendarSyncTarget: CalendarSyncTarget?
    private struct CalendarSyncTarget: Identifiable {
        let id = UUID()
        let taskID: UUID?
        let filter: CalendarSyncPanelPage.Filter
    }
    var busySpans: [CalendarBusySpan] {
        guard includeCalendar, rendered == request, CalendarBusyFeed.readable else { return [] }
        return calendarPage?.calendar.spans ?? []
    }
    @UIState var dragSession = UUID()
    @UIState var activeDraggedItem: PlanItem?
    @UIState var focusedTaskID: UUID?
    @UIState var timelineTaskIDs = Set<UUID>()
    @UIState var quickRescheduleTarget: PlanItem?
    @UIState var quickMoveToast: (token: PlanStore.QuickMoveUndo, message: String, canEditReason: Bool)?
    @AppStorage(PlannerDisplayPolicy.calendarSortKey) var calendarSortRaw = TaskBoardSortPreset.manual.rawValue
    @AppStorage(PlannerDisplayPolicy.quadrantSortKey) var quadrantSortRaw = TaskBoardSortPreset.manual.rawValue
    @AppStorage(TaskBoardUI.sortKey) var boardSortRaw = TaskBoardSortPreset.manual.rawValue
    @AppStorage(TaskBoardUI.showDoneKey) var boardShowsDone = TaskBoardUI.showDoneByDefault
    @UIState var smartViews = [PlannerSmartView]()
    @UIState var smartViewEditor: PlannerSmartViewEditor?
    @UIState var viewTemplateRequest: PlannerViewTemplateRequest?
    @UIState var appliedTemplatePage: Section?
    @UIState var boardDisplayRevision = UUID()
    @UIState var headingRequest: ProjectHeadingRequest?
    var isWideForBacklog: Bool { size.width >= WeekBacklogModel.wideThreshold }
    var backlogVisible: Bool {
        filter.scope == .week && inspector.item == nil && (isWideForBacklog ? backlogPreferredOpen : narrowBacklogOpen)
    }
    var viewingProjects: Bool { section == .projects && model.omniEnabled }
    var viewingToday: Bool { section == .today }
    @UIState var boardSession = PlannerBoardSession()
    @UIState var quadrantUndo: PlanQuadrantMove.Undo?
    @UIState var quadrantInsertion: PlanQuadrant?
    @UIState var quadrantSettingsRevision = UUID()
    @UIState var boardSheetPresented = false
    @UIState private var ganttSheetPresented = false
    @StateObject var goalsNav = GoalsNavigationState()
    @StateObject var goalFilterCache = GoalPlannerFilterCache()
    @UIState var goalSelection: GoalPlannerFilter?
    @AppStorage(GoalsUI.entryVisibleKey) var goalsEntryVisible = GoalsUI.entryDefault
    var viewingTaskBoard: Bool { section == .taskBoard }
    var viewingQuadrants: Bool { section == .quadrants }
    var viewingGantt: Bool { section == .gantt }
    var viewingGoals: Bool { section == .goals }
    @UIState var pageStateAccess: PageStateAccess
    var ganttContext: PlanWorkScope.GanttContext? {
        viewingGantt ? .init(filter: filter, zoom: ganttZoom, selection: ganttSelection) : nil
    }
    var viewingCalendar: Bool { !viewingProjects && !viewingToday && !viewingGantt && !viewingQuadrants && !viewingTaskBoard && !viewingGoals }

    init(model: Workspace, seed: PlanItem? = nil, size: CGSize? = nil, filter: PlanFilter = PlanFilter(),
         startToday: Bool = false, embedded: Bool = false,
         completionWriter: OmniTaskWriter = OmniTaskWriter(), completionReader: OmniPlanReader = OmniPlanReader()) {
        self.model = model
        self.store = model.plans
        self.sync = model.omniRefresh
        self.writes = model.omniWrites
        self.calendarSync = model.calendarSync
        self.completionWriter = completionWriter
        self.completionReader = completionReader
        self.seed = seed
        self.size = size ?? Layout.size
        self.embedded = embedded
        let target = embedded ? nil : model.planner.companionEntry
        let jump = seed == nil && !startToday && model.companionEnabled && target?.request.version == model.plans.generation ? target : nil
        // Keep this decision for the whole sheet, even after consuming the
        // one-shot request and SwiftUI rebuilding the view from the workspace.
        let inspecting = seed != nil && seed?.id == model.planner.inspectionID
        let temporary = !embedded && (inspecting || model.planner.quickRequest != nil)
        _pageStateAccess = State(initialValue: temporary ? .temporary : .pending)
        self.restoresPageState = !embedded && seed == nil && !startToday && jump == nil && !temporary
        _companionStart = State(initialValue: jump)
        _initialProjectID = State(initialValue: jump?.gantt == false ? jump?.project : nil)
        _projectEntry = State(initialValue: jump?.folder)
        var filter = filter
        if jump?.gantt == true, let id = jump?.project {
            filter = PlanFilter()
            filter.source = .omniFocus
            _ganttSelection = State(initialValue: GanttSelection(projects: [id]))
        }
        _filter = State(initialValue: filter)
        _todayFilter = State(initialValue: .init(customer: filter.customer))
        let normal: Section = startToday && seed == nil ? .today : .calendar
        _sheetSection = State(initialValue: jump.map { $0.gantt ? .gantt : .projects } ?? normal)
    }

    var request: PlanRequest {
        PlanRequest(version: store.generation, restricted: store.preferences.workScope.active,
                    filter: filter, omniEnabled: model.omniEnabled,
                    projectDisplay: model.appearance.projectDisplay, calendarEnabled: includeCalendar,
                    calendarRevision: calendarRevision, zone: .current,
                    today: PlanPolicy.calendar.startOfDay(for: .now),
                    timeline: (filter.scope == .day && dayMode == PlanRequest.dayTimeline) ||
                              (filter.scope == .week && weekMode == PlanRequest.weekGrid),
                    backlog: backlogFilter,
                    onlyUnfinished: viewingCalendar && filter.scope != .review && onlyUnfinished,
                    calendarSyncOrigins: calendarSyncOrigins,
                    weekBreakdown: viewingCalendar && filter.scope == .week && !onlyUnfinished ? weekBreakdown : nil,
                    sort: viewingCalendar ? TaskBoardSortPreset.resolve(calendarSortRaw) : .manual,
                    goalTaskIDs: activeGoalTaskIDs)
    }
    private var activeGoalTaskIDs: Set<UUID>? {
        guard goalsEntryVisible, viewingCalendar, filter.scope != .review, let goalSelection else { return nil }
        return goalFilterCache.resolve(selection: goalSelection, model: model, store: store)
    }
    private var calendarSyncOrigins: Set<PlanOrigin> {
        guard viewingCalendar, includeCalendar, calendarSync.config.enabled else { return [] }
        var origins = calendarSync.config.origins
        if !model.omniEnabled || sync.requiresRefresh { origins.remove(.omniFocus) }
        return origins
    }
    var group: PlanGroup { store.preferences.group }
    var plain: Bool { paperStyle == .plain }
    var compact: Bool { plannerWorkWidth < Layout.workArea }
    var compactHeader: Bool {
        size.width < Layout.base.width || (viewingCalendar && (model.omniEnabled || inspector.item != nil)
            && size.width < Layout.workArea + PlanTaskInspector.width)
    }
    var activeCustomer: OmniCustomerScope? {
        guard model.omniEnabled, !viewingProjects else { return nil }
        if viewingToday {
            return todayFilter.folderID.map {
                OmniCustomerScope(folderID: $0, projectID: todayFilter.projectID, tagID: todayFilter.tagID,
                                  sources: todayFilter.sources)
            }
        }
        return filter.customer
    }

    @UIState var inlineCreationTransition: PlanInlineCreationTransition?

    private var canShowSnapshot: Bool {
        if request.version != rendered?.version {
            return store.issue == nil &&
                inlineCreationTransition?.allows(from: rendered, to: request, createdID: createdID) == true
        }
        guard request.calendarEnabled == rendered?.calendarEnabled, request.calendarRevision == rendered?.calendarRevision,
              request.omniEnabled == rendered?.omniEnabled, request.version == rendered?.version,
              request.onlyUnfinished == rendered?.onlyUnfinished, request.activeBreakdown == rendered?.activeBreakdown,
              request.timeline == rendered?.timeline, request.filter.scope == rendered?.filter.scope,
              request.goalTaskIDs == rendered?.goalTaskIDs else { return false }
        if request.restricted || rendered?.restricted == true { return rendered == request }
        guard filter.customer != nil || rendered?.filter.customer != nil else { return true }
        return rendered == request
    }

    private var shouldClearInlineTransition: Bool {
        guard let transition = inlineCreationTransition else { return false }
        if store.issue != nil || !viewingCalendar || rendered == request { return true }
        return !transition.allows(from: rendered, to: request, createdID: createdID)
    }
    var permitsViewTemplate: Bool {
        canMutatePlanner && !importing && !writes.busy && !calendarSync.busy && !model.inProgress &&
            !inspector.protectsInput && inspector.pending == nil && !boardSheetPresented && !ganttSheetPresented &&
            store.issue == nil && dialog == nil && smartViewEditor == nil && headingRequest == nil &&
            pendingTimeCheck == nil
    }

    private var busyOutsideDialog: Bool {
        if headingRequest != nil || viewTemplateRequest != nil || quickRoutine != nil { return true }
        if calendarSyncTarget != nil || smartSlot != nil || weekReflection || weeklyGoals || inspector.protectsInput ||
            pendingTimeCheck != nil || meetingConfirmation != nil { return true }
        if viewingTaskBoard && boardSheetPresented { return true }
        if viewingGantt && ganttSheetPresented { return true }
        return entering || confirmClear || pendingRegroup != nil || pendingFolder != nil || (seed != nil && !openedSeed)
    }

    // The OmniFocus sync details sheet is read-only. Opening it during an import
    // must not cancel the import or prevent an explicitly requested retry.
    private var blocksSync: Bool {
        if busyOutsideDialog { return true }
        if case .syncDetails = dialog { return false }
        return dialog != nil
    }

    // Some sheets intentionally allow sync, but no sheet should be replaced
    // by an unrelated navigation command or incoming URL.
    private var hasHomeDialog: Bool {
        dialog != nil || headingRequest != nil || viewTemplateRequest != nil || weeklyGoals || capacityPopover || awaitItem != nil || quickRescheduleTarget != nil ||
            confirmSync || associationFailed || inspector.pending != nil || reportDraft?.automatic == true
    }

    var showsCalendarSync: Bool {
        viewingCalendar && calendarSync.config.enabled && includeCalendar &&
            CalendarBusyFeed.enabled && CalendarBusyFeed.readable
    }

    var canOpenCalendarSync: Bool {
        !busyOutsideDialog && dialog == nil && !importing && !writes.busy && !calendarSync.busy &&
            store.issue == nil && !capacityPopover && awaitItem == nil && quickRescheduleTarget == nil &&
            !confirmSync && meetingConfirmation == nil
    }

    func openCalendarSync(_ item: PlanItem? = nil, filter: CalendarSyncPanelPage.Filter = .all) {
        guard showsCalendarSync, canOpenCalendarSync else { return }
        if let item {
            guard let calendarPage, calendarSyncAction(calendarPage)?.allows(item) == true,
                  store.items.contains(item) else {
                CalendarSyncPolicy.log.warning("Calendar preview rejected a stale task menu")
                problem = CalendarSyncPolicy.changed.message
                return
            }
        }
        CalendarSyncPolicy.log.debug("Calendar preview opened, single task=\(item != nil, privacy: .public)")
        calendarSyncTarget = CalendarSyncTarget(taskID: item?.id, filter: filter)
    }

    var canReturnToCompanion: Bool {
        guard let jump = companionStart else { return false }
        return jump.request.version == store.generation && !blocksSync && !importing && !writes.busy &&
            model.companionEnabled && !sync.requiresRefresh && !completing && reportDraft == nil &&
            awaitItem == nil && !confirmSync && meetingConfirmation == nil && quickRescheduleTarget == nil &&
            activeDraggedItem == nil && model.focusSession == nil
    }

    func returnToCompanion() {
        guard canReturnToCompanion, let jump = companionStart else { return }
        do {
            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
            try store.checkRevision(jump.request.version)
            model.panel = .companion(jump.request)
        } catch { feedback = OmniSafety.stale.message }
    }

    func finishForCompanion() -> Bool {
        let pending = busyOutsideDialog || reportDraft != nil || awaitItem != nil || confirmSync ||
            meetingConfirmation != nil || quickRescheduleTarget != nil || activeDraggedItem != nil || completing
        return Self.finishForCompanion(in: model, dialog: dialog, pending: pending)
    }

    // Never let an incoming URL close a planner. This runs only for an
    // explicitly requested departure after a successful, verified switch.
    static func finishForCompanion(in model: Workspace, dialog: PlanDialog?, pending: Bool) -> Bool {
        guard case .perspectives = dialog, model.presentingPlanner, !pending,
              model.companionEnabled, model.canSwitchEditor, model.writingReader?.writing == nil,
              model.focusSession == nil, !model.omniWrites.busy, model.omniRefresh.reading == nil,
              !model.omniRefresh.requiresRefresh, model.plans.issue == nil else { return false }
        model.finishPlannerHome()
        model.panel = nil
        return true
    }

    @ViewBuilder private var sectionContent: some View {
        Group {
        if let issue = store.issue {
            VStack(spacing: Layout.gap) {
                BlankState(symbol: "externaldrive.badge.exclamationmark", title: "计划归档不可用", detail: issue)
                Button("重新载入") { store.reload() }
            }
        } else if viewingGoals {
            GoalsCenterView(
                model: model,
                goalStore: model.goals,
                planStore: store,
                nav: goalsNav,
                compact: compact,
                openTask: edit,
                openWeekGrid: { weekStart in
                    filter.scope = .week
                    filter.focus = weekStart
                    weekMode = PlanRequest.weekGrid
                    backlogPreferredOpen = true
                    narrowBacklogOpen = true
                    backlogFilter = .unscheduled
                    backlogQuery = ""
                    goalSelection = GoalPlannerFilter.selection(for: goalsNav.selectedCycleID, weekStart: weekStart, in: model.goals)
                    section = .calendar
                },
                openGantt: { section = .gantt },
                openDocument: { key in
                    do { try model.revealPlan(PlanItem(title: "", key: key)) }
                    catch { problem = error.localizedDescription }
                }
            )
            .disabled(importing || writes.busy)
        } else if viewingTaskBoard {
            linkedTaskBoard
        } else if viewingQuadrants {
            quadrantBoard.disabled(importing)
        } else if viewingGantt {
            GanttView(store: store, ganttWorkspace: model, filter: $filter, zoom: $ganttZoom, selection: $ganttSelection,
                      omniEnabled: model.omniEnabled, protectedRoots: { model.shelves.map(\.library.root) + [Desktop.home] }, edit: edit, workAction: ganttWork,
                      create: { day, projects in
                          create(.init(version: store.generation, day: day, filter: filter, ganttProjects: projects))
                      }, createdID: createdID, creationVisibility: creationVisibility,
                      anchor: ganttAnchor, move: previewMove,
                      moveFourWay: previewFourWayMove, regroup: previewRegroup,
                      revealDocument: reveal, sheetChanged: { ganttSheetPresented = $0 })
                .disabled(importing || writes.busy)
        } else if viewingToday {
            OmniTodayView(store: store, filter: $todayFilter, scope: $todayScope, created: $createdToday,
                          completion: completion,
                          edit: edit, toggle: toggle, write: compose, locate: locate,
                          read: { confirmSync = true }, open: openInOmni, reveal: reveal,
                          workspace: model, createdOutside: { creationOutside() },
                          origin: filter.source, showTimeline: showTodayTimeline,
                          closeDay: openTodayClosing, continueTask: openTaskProgress)
                .disabled(importing || writes.busy)
        } else if viewingProjects {
            OmniProjectsView(model: model, store: store, edit: edit, read: { confirmSync = true }, write: compose,
                             reveal: $revealTask, completion: completion, toggleTask: toggle,
                             initialFolderID: projectEntry, initialProjectID: initialProjectID, initialSources: projectSources, openFolder: openFolder,
                             createdID: createdID, creationVisibility: creationVisibility,
                             sourcesChanged: { projectSources = $0 }, folderChanged: { projectEntry = $0 },
                             detailed: { compose($0, detailed: true) }, deliver: openDelivery,
                             triage: { dialog = .inbox($0) })
                .disabled(importing)
        } else if let calendarPage, canShowSnapshot {
            let awaitingVersion = rendered?.version != request.version
            content(calendarPage)
                .disabled(importing || rendered != request)
                .allowsHitTesting(!awaitingVersion)
        } else if let problem {
            BlankState(symbol: "exclamationmark.circle", title: "无法显示计划", detail: problem)
        } else {
            ProgressView().controlSize(.small)
        }
        }
        .task(id: shouldClearInlineTransition) {
            if shouldClearInlineTransition { inlineCreationTransition = nil }
        }
    }

    @ViewBuilder private var plannerPane: some View {
        if viewingCalendar && filter.scope == .week {
            // The week has independent scrollers below the fixed filters.
            sectionContent
        } else {
            PlannerWorkPane(split: split, content: sectionContent)
        }
    }

    private var plannerSurface: some View {
        VStack(spacing: .zero) {
            Group {
                if viewingCalendar { header } else { projectHeader }
            }.disabled(inspector.dirty || pendingTimeCheck != nil)
            if !plain { Divider() }
            if let activeCustomer {
                CustomerScopeBar(store: store, scope: activeCustomer, showConditions: !viewingToday,
                                 choose: { dialog = .customer }, clear: { setCustomer(nil) },
                                 open: { showProjects(activeCustomer.folderID) }, switchSources: switchSources)
                    .disabled(importing || store.issue != nil || inspector.dirty)
            }
            if model.omniEnabled {
                AwaitRecoveryBar(model: model, store: store, sync: model.omniRefresh).disabled(inspector.dirty)
            }
            HStack(spacing: .zero) {
                plannerPane
                    .environment(\.requestAwait, { item in
                        guard !entering, !importing, dialog == nil, store.items.contains(item) else { return }
                        awaitItem = item
                    })
                    // Keep the editor mounted across calendar refreshes, including a permission prompt.
                    .sheet(isPresented: $capacityPopover) {
                        PlanCapacityPopover(store: store, calendarFirst: calendarFirst) { capacityPopover = false }
                    }
                    .sheet(item: $awaitItem) { item in AwaitPanel(model: model, item: item) }
                    .environment(\.inlineTask, inlineAccess)
                    .disabled(inlinePreparation != nil || inspector.dirty || pendingTimeCheck != nil)
                    .environment(\.planInsertion, insertionAction)
                    .frame(width: split.viewportWidth)
                    .frame(maxHeight: .infinity)
                    .background(plain ? Ink.sheet : Ink.paper)
                    .clipped()
                    .overlay(alignment: .top) { timeCheckIndicator }
                inspectorPane
            }
            .environment(\.projectHeadingAccess, projectHeadingAccess)
            if let undo = store.smartBatchUndo, undo.version == store.generation,
               undo.calendarRevision == calendarSync.receiptRevision {
                batchUndoBar(undo)
            } else if let toast = quickMoveToast {
                WeekQuickMoveToast(
                    message: toast.message,
                    canEditReason: toast.canEditReason,
                    onUndo: undoQuickMove,
                    onUpdateReason: updateQuickMoveReason,
                    onDismiss: { quickMoveToast = nil }
                ).padding(.horizontal, Layout.margin).disabled(inspector.dirty)
            }
            if let inlineEntry {
                InlineTaskBar(entry: inlineEntry, cancel: cancelInline)
            } else if inlinePreparation != nil {
                ProgressView(InlinePlanUI.preparing).controlSize(.small).frame(height: Layout.footer)
            } else {
                footer.disabled(inspector.dirty || pendingTimeCheck != nil)
            }
        }
        .disabled(completing)
        .interactiveDismissDisabled(completing || entering || inspector.dirty || model.planner.planWrites.busy)
        .frame(width: size.width, height: size.height)
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private var calendarLifecycle: some View {
        plannerSurface
        .onReceive(CalendarBusyFeed.changes) { change in
            store.captureWeekIfNeeded()
            if change.name == CalendarBusyFeed.refresh || includeCalendar || rendered?.zone != .current ||
                rendered?.today != PlanPolicy.calendar.startOfDay(for: .now) { calendarRevision = UUID() }
        }
        .task(id: pendingTimeCheck?.id) {
            if let check = pendingTimeCheck { await checkTimeProposal(check) }
        }
        .onChange(of: entering) { _, active in
            let scope = viewingTaskBoard ? "board" : (viewingQuadrants ? "quadrants" : "other")
            let preparing = inlinePreparation != nil
            PlanWorkflow.log.debug("Inline draft boundary changed, active=\(active, privacy: .public), preparing=\(preparing, privacy: .public), view=\(scope, privacy: .public)")
            if active, !inspector.dirty { inspector.reset() }
            if !active { savePageState() }
        }
        .task(id: viewingCalendar ? request : nil) {
            if viewingCalendar { await observeCalendar(request) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            if viewingTaskBoard || viewingQuadrants { refreshBoardDates() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            store.captureWeekIfNeeded()
            if viewingCalendar { calendarRevision = UUID() }
            if viewingTaskBoard || viewingQuadrants { refreshBoardDates() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            store.captureWeekIfNeeded()
            if viewingCalendar { calendarRevision = UUID() }
            if viewingTaskBoard || viewingQuadrants { refreshBoardDates() }
        }
    }

    private var navigationLifecycle: some View {
        calendarLifecycle
        .onAppear {
            restorePageStateIfNeeded()
            loadSmartViews()
            applyQuickRequest()
            store.captureWeekIfNeeded()
            model.planner.companionEntry = nil
            model.editingPlan = blocksSync
            model.plannerVisible = true
        }
        .onPreferenceChange(TimelineVisibleTasks.self) { ids in
            timelineTaskIDs = ids
            if request.timeline, let focusedTaskID, !ids.contains(focusedTaskID) { self.focusedTaskID = nil }
        }
        .onChange(of: request) { _, next in
            focusedTaskID = nil
            if let quickRoutine, next.version != quickRoutine.version || next.filter.scope != .day ||
                next.filter.focus != next.today { self.quickRoutine = nil }
        }
        .onChange(of: rendered) { _, _ in openQuickRoutineIfReady() }
        .onChange(of: problem) { _, value in if value != nil { quickRoutine = nil } }
        .onChange(of: store.issue) { _, value in if value != nil { quickRoutine = nil } }
    }

    private var feedbackLifecycle: some View {
        navigationLifecycle
        .onChange(of: sync.reading) { _, state in
            if state != nil { clearFeedback() }
        }
        .onChange(of: store.generation) { _, version in
            if workUndo?.version != version { workUndo = nil }
            if quadrantUndo?.version != version { quadrantUndo = nil }
            if quickMoveToast?.token.version != version { quickMoveToast = nil }
            activeDraggedItem = nil
            dragSession = UUID()
        }
        .task(id: quickMoveToast?.token.version) {
            guard let version = quickMoveToast?.token.version else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if quickMoveToast?.token.version == version { quickMoveToast = nil }
        }
        .task(id: PlanInlineCreationTransition.highlightTimerID(
            createdID: createdID, transition: inlineCreationTransition
        )) {
            guard viewingCalendar,
                  let id = PlanInlineCreationTransition.highlightTimerID(
                      createdID: createdID, transition: inlineCreationTransition
                  )
            else { return }
            do { try await Task.sleep(for: PlanCreationUI.highlightDuration) } catch { return }
            if !Task.isCancelled,
               PlanInlineCreationTransition.highlightTimerID(
                   createdID: createdID, transition: inlineCreationTransition
               ) == id {
                createdID = nil
            }
        }
        .onChange(of: inspectorScope) { _, _ in
            if inspector.item != nil { inspector.close() }
            quickMoveToast = nil
        }
    }

    private var plannerLifecycle: some View {
        feedbackLifecycle
        .onChange(of: goalsEntryVisible) { _, visible in
            if !visible && viewingGoals { section = .calendar }
        }
        .onChange(of: section) { _, current in
            if current != .calendar { quickRoutine = nil }
            preparingProgress = nil
            if embedded { clearFeedback() }
            if !inspector.dirty { inspector.reset() }
            pendingTimeCheck = nil
            weekBreakdown = nil
            focusedTaskID = nil
            createdID = nil
            if current != .today { createdToday = nil }
            if current != .taskBoard { boardSheetPresented = false }
            if current != .projects { initialProjectID = nil }
            if current != .gantt { ganttSheetPresented = false }
            if current != .quadrants && current != .taskBoard { quadrantUndo = nil }
            if current != .quadrants { quadrantInsertion = nil }
            if current != .taskBoard {
                boardSession.creation = nil
                boardSession.created = nil
                boardSession.continuing = false
            }
            boardSession.refreshDates(now: .now, zone: .current)
            dragSession = UUID()
            if current != .gantt {
                ganttZoom = .day
                ganttSelection = GanttSelection()
                pendingFolder = nil
            }
            savePageState()
        }
        .onChange(of: pageStateSignature) { _, _ in savePageState() }
        .onChange(of: model.omniEnabled) { _, enabled in
            // Never widen a report or reschedule against a different directory after a toggle.
            weekReflection = false
            weeklyGoals = false
            smartSlot = nil
            pendingTimeCheck = nil
            meetingConfirmation = nil
            if case .workload = dialog { dialog = nil }
            workUndo = nil
            if !enabled {
                if let request = headingRequest, request.item == nil || request.item?.origin == .omniFocus {
                    headingRequest = nil
                }
                if section == .projects { section = .calendar }
                todayFilter = .init()
                todayScope = .all
                revealTask = nil
                projectEntry = nil
                projectSources = .omni
                if filter.customer != nil { setCustomer(nil) }
                if case .customer = dialog { dialog = nil }
                if case .execution = dialog { dialog = nil }
                if case .inbox = dialog { dialog = nil }
                if case .quadrantMove = dialog { dialog = nil }
                if case .quadrantSettings = dialog { dialog = nil }
                confirmSync = false
                pendingClear = nil
                if case .syncDetails = dialog { dialog = nil }
                if case .perspectives = dialog { dialog = nil }
                if case .projectTemplate = dialog { dialog = nil }
                if case .sop = dialog { dialog = nil }
                if case .sopRecovery = dialog { dialog = nil }
                if case .materialReview = dialog { dialog = nil }
                if filter.source == .omniFocus { filter.source = nil }
                if inspector.item?.origin == .omniFocus { inspector.close() }
            }
        }
        .onChange(of: entering || inspector.protectsInput || pendingTimeCheck != nil, initial: true) { _, pending in
            if embedded && model.showingPlannerHome { model.planner.homeDraft = pending }
        }
        .onChange(of: hasHomeDialog, initial: true) { _, active in
            if embedded && model.showingPlannerHome { model.planner.homeDialog = active }
        }
        .onChange(of: blocksSync) { _, blocked in
            model.editingPlan = blocked
        }
        .onDisappear {
            savePageState()
            preparingProgress = nil
            afterProgress = nil
            inlinePreparation = nil
            model.plannerVisible = false
            sync.plannerClosed()
            model.editingPlan = false
        }
    }

    private var plannerContent: some View {
        plannerLifecycle
        // Keep the editor mounted while a successful save rebuilds the underlying week.
        .sheet(isPresented: $weeklyGoals) {
            ProjectWeeklyGoalPanel(store: store, start: filter.interval.start, omniEnabled: model.omniEnabled)
                .paperTint()
        }
        .sheet(item: $viewTemplateRequest, onDismiss: {
            if appliedTemplatePage == section { feedback = PlannerTemplateUI.viewApplied }
            appliedTemplatePage = nil
        }) { templateSheet($0) }
        .sheet(item: $headingRequest) { headingEditor($0) }
        .sheet(item: $smartViewEditor) { editor in
            PlannerSmartViewSheet(view: editor.view) { view in
                saveSmartView(view, replacing: editor.originalID)
            }.paperTint()
        }
        .sheet(isPresented: $weekReflection) {
            WeekReflectionView(model: model, store: store, filter: filter, omniEnabled: model.omniEnabled) { item, scope in
                guard weekReflection, scope == filter, !entering, !importing, !writes.busy,
                      !inspector.dirty, inspector.pending == nil, pendingTimeCheck == nil,
                      dialog == nil, store.issue == nil, store.items.contains(item) else { return false }
                weekReflection = false
                edit(item)
                return true
            }.paperTint()
        }
        .sheet(item: $smartSlot) { suggestion in
            smartSlotPanel(suggestion).paperTint()
        }
        .sheet(item: $quickRescheduleTarget) { target in
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                Text("快速改期 · \(target.title)").font(.headline).lineLimit(1)
                Divider()
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    QuickRescheduleMenuContent(item: target, today: .now) { day, reason in
                        guard !entering else {
                            PlanWorkflow.log.debug("Blocked quick reschedule during inline draft")
                            return
                        }
                        quickRescheduleTarget = nil
                        handleQuickReschedule(target, to: day, reason: reason)
                    }
                }
                .buttonStyle(.plain)
                .disabled(entering)
                Divider()
                HStack {
                    Spacer()
                    Button(Layout.cancel) { quickRescheduleTarget = nil }.keyboardShortcut(.cancelAction)
                }
            }
            .padding(Layout.margin)
            .frame(width: 300)
            .mistSheet().foregroundStyle(Ink.primary)
        }
        // Keep the sheet mounted while accepting an event rebuilds the underlying day or week.
        .sheet(item: $calendarSyncTarget) { target in
            CalendarSyncPanel(model: model, taskID: target.taskID, initialFilter: target.filter).paperTint()
        }
        .onKeyPress(phases: .down) { press in
            guard calendarSyncTarget == nil, !weekReflection, !weeklyGoals, smartSlot == nil, inspector.item == nil,
                  pendingTimeCheck == nil, meetingConfirmation == nil else { return .ignored }
            return handlePlannerKeyPress(press)
        }
        .sheet(item: $dialog, onDismiss: {
            if afterProgress != nil { followProgress() }
            else if reportDraft?.automatic == true { openReportDraft() }
        }) { active in
            sheet(active).paperTint()
        }
    }

    private var plannerWithDialogs: some View {
        plannerContent
        .alert(MeetingSchedule.confirm, isPresented: Binding(
            get: { meetingConfirmation != nil }, set: { if !$0 { meetingConfirmation = nil } }
        ), presenting: meetingConfirmation) { confirmation in
            Button(Layout.cancel, role: .cancel) {}
            Button(PlannerTimeCheck.findSlot) {
                guard request == confirmation.request else { problem = PlanArchivePolicy.stale.message; return }
                suggestAlternative(confirmation.proposal)
            }
            Button(MeetingSchedule.proceed) {
                guard request == confirmation.request else { problem = MeetingSchedule.unknown; return }
                confirmTimeProposal(confirmation)
            }
        } message: { confirmation in
            Text(verbatim: confirmation.notice + PlanReport.Format.paragraph + MeetingSchedule.detail)
        }
        .alert(PlanCreationUI.partial, isPresented: $associationFailed) {
            Button(PlanCreationUI.close, role: .cancel) {}
        }
        .alert("移动到其他项目", isPresented: Binding(
            get: { pendingRegroup != nil }, set: { if !$0 { pendingRegroup = nil } }
        ), presenting: pendingRegroup) { change in
            Button(Layout.cancel, role: .cancel) {}
            Button("移动") {
                perform {
                    guard viewingGantt, dialog == nil, !importing, !writes.busy else { throw PlanArchivePolicy.stale }
                    try change.saveLocal(in: store)
                    feedback = "已更改任务项目，排期保持不变。"
                }
            }
        } message: { Text(verbatim: $0.description) }
        .alert(GanttWorkAction.confirm, isPresented: Binding(
            get: { pendingFolder != nil }, set: { if !$0 { pendingFolder = nil } }
        ), presenting: pendingFolder) { proposal in
            Button(Layout.cancel, role: .cancel) {}
            Button(GanttWorkAction.review) {
                let input = proposal.input
                perform {
                    guard !importing, !writes.busy else { throw OmniWritePolicy.busy }
                    guard dialog == nil, currentWork(input) else { throw PlanWorkScope.stale }
                    dialog = .workScope(input)
                }
            }
        } message: { proposal in
            Text(verbatim: GanttWorkAction.warning(proposal.folder))
        }
    }

    var body: some View {
        plannerWithDialogs
        .modifier(GoalTaskOutcomeSync(model: model, goalStore: model.goals, planStore: store))
        .alert("从 OmniFocus 读取计划", isPresented: $confirmSync) {
            Button(Layout.cancel, role: .cancel) {}
            Button("读取并更新") { refreshManually() }
        } message: { Text(Layout.refreshNotice + (store.catalog == nil ? Layout.upgrade : "")) }
        .alert(pendingClear?.historyOnly == true ? Layout.Cleanup.historyTitle : Layout.Cleanup.copyTitle,
               isPresented: Binding(get: { confirmClear }, set: { if !$0 { pendingClear = nil } }),
               presenting: pendingClear) { request in
            Button(Layout.cancel, role: .cancel) {}
            Button(request.historyOnly ? Layout.Cleanup.historyAction : Layout.Cleanup.copyAction, role: .destructive) {
                perform { try clearRemote(request) }
            }
        } message: { request in
            if request.historyOnly {
                Text(Layout.Cleanup.historyNotice)
            } else {
                Text(Layout.clearNotice + (store.preferences.workScope.requiresCatalog ? Layout.Work.clearNotice : ""))
            }
        }
    }

    private func clearRemote(_ request: PlanStore.RemoteCleanup) throws {
        guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
        guard !importing, !writes.busy else { throw OmniWritePolicy.busy }
        guard request == store.remoteCleanup else { throw PlanArchivePolicy.stale }
        if request.historyOnly {
            if try store.clearRemote(request) { feedback = Layout.Cleanup.historyDone }
            else { problem = Layout.Cleanup.incomplete }
            return
        }
        try store.checkRevision(request.version)
        guard try model.awaitOperation.journal.read().pending == nil else { throw AwaitJournal.Policy.stale }
        try model.configureExtensions { try $0.setRefresh(.manual) }
        let historyCleared = try store.clearRemote(request)
        filter.customer = nil
        projectEntry = nil
        projectSources = .omni
        createdToday = nil
        todayFilter = .init()
        todayScope = .all
        filter.source = nil
        filter.selected.removeAll()
        if historyCleared { feedback = Layout.Cleanup.copyDone }
        else { problem = Layout.Cleanup.copyDone + Layout.Cleanup.incomplete }
    }
}

extension PlanCenter {
    private enum BatchUndoUI {
        static let restored = "已恢复本次批量排期前的本机安排。"
        static func message(_ count: Int) -> String { "已在本机安排 \(count) 项任务" }
    }

    private func batchUndoBar(_ undo: PlanStore.SmartBatchUndo) -> some View {
        WeekQuickMoveToast(
            message: BatchUndoUI.message(undo.count), canEditReason: false,
            onUndo: {
                guard !calendarSync.busy, !writes.busy, !importing, !inspector.dirty,
                      !entering, dialog == nil, pendingTimeCheck == nil else { return }
                perform {
                    try store.undoSmartBatch(undo, calendarRevision: calendarSync.receiptRevision)
                    feedback = BatchUndoUI.restored
                }
            },
            onUpdateReason: { _ in },
            onDismiss: { store.dismissSmartBatchUndo(undo) }
        )
        .padding(.horizontal, Layout.margin)
        .disabled(calendarSync.busy || writes.busy || importing || inspector.dirty || entering || pendingTimeCheck != nil)
    }
}
