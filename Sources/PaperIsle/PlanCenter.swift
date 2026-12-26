import AppKit
import SwiftUI
import IsleCore
import OSLog

enum PlannerLayout {
    enum Work {
        static let title = "工作范围", active = "已限定工作范围"
        static let icon = "line.3.horizontal.decrease.circle"
        static let selectedIcon = "line.3.horizontal.decrease.circle.fill"
        static let hint = "按文件夹和项目限定计划、进度与工作报告。保留原任务与整周快照。"
        static let undo = "撤销工作范围修改", undoIcon = "arrow.uturn.backward"
        static let saved = "范围已更新", restored = "范围已还原"
        static let clearNotice = "工作范围设置会保留，目录不可用时可在「工作范围」移除失效的文件夹。"
    }
    static let base = CGSize(width: 1_078, height: 656)
    static let min = CGSize(width: 840, height: 504)
    static let max = CGSize(width: 1_500, height: 910)
    static let margin: CGFloat = 18
    static let topHeight: CGFloat = 60
    static let footer: CGFloat = 38
    static let gap: CGFloat = 12
    static let stripHeight: CGFloat = 30
    static let pickerWidth: CGFloat = 248
    static let compactPicker: CGFloat = 216
    static let dateSeparator = "/", rangeSeparator = " – "
    static let previousDay = -1
    static let periodScale = 0.85
    static let filterWidth: CGFloat = 100
    static let pillLabelWidth: CGFloat = 62
    static let projectLabelWidth: CGFloat = 275
    static let projectDisplayHelp = "更改筛选和任务上的项目名称，保留当前选择。自动模式在重名时补充上级路径。"
    static let unionHint = " · 多选取并集"
    static let tagChooser = "全部标签"
    static let moreGroups = "更多"
    static let tagChooserHelp = "按名称或完整路径查找标签，包括当前范围内没有任务的标签。"
    static let compactLabelLength = 5
    static let editorHeight: CGFloat = 504
    static let fieldWidth: CGFloat = 72
    static let statValue: CGFloat = 25
    static let previewLimit = 5
    static let workArea: CGFloat = 990
    static let filterLimit = 150
    enum Plain {
        static let title: CGFloat = 22
        static let compactTitle: CGFloat = 19
        static let periodScale = 0.82
        static let filterSpacing: CGFloat = 8
        static let countTint = 0.8
    }
    static let cancel = "取消"
    static let weekCenter = "周复盘…"
    static let weekHelp = "查看整周快照、跟进任务、安排下周和查看历史统计"
    static let weekSymbol = "calendar.badge.clock"
    static let report = "生成报告…"
    static let reportHint = "预览当前筛选范围，复制 Markdown、另存为文件或转为笔记"
    static let emptyReport = "当前范围没有可生成报告的任务"
    static let reportIcon = "doc.text"
    static let noteUnavailable = "个人知识库暂不可用，未创建笔记。"
    static let upgrade = "首次写入新版排期或同步扩展信息时会保留旧计划备份。升级后的计划需用纸屿 0.62.0 或更高版本打开。"
    static let refreshNotice = "读取默认数据库的文件夹、项目和全部任务，包括空项目、父子关系、全部标签、日期与状态。在本机保存明文副本，不读取备注或附件。最多 \(PlanPolicy.maxRemote) 项任务。外部计划日变化时更新本机排期。"
    static let clearNotice = "将停止自动刷新，移除本机项目目录、常用文件夹筛选、项目与文档的关联、外部任务副本及其排期、改期历史、备注和周快照条目。周统计随之更新。手写复盘、原始任务、任务与文档的本机关联和其他计划保留。"
    static let linked = "已在本机关联文档。", unlinked = "已解除本机关联。"
    static let projectTitle = "OmniFocus 项目"
    static let projects = "项目"
    static let projectIcon = "folder"
    static let back = "返回日历"
    static let backIcon = "chevron.left"
    static let empty = "按日期新建，或从文档和任务清单加入计划。"
    static let compactHint = "完成率不含取消项和临时工作"
    static let calendarHint = compactHint + " · 多选按任务去重"
    static let showCancelled = "显示已取消任务"
    static let hideCancelled = "隐藏已取消任务"
    static let cancellationHelp = "只切换当前计划窗口的显示范围。取消项不计入完成率，复盘始终保留取消记录。"
    static func revealCancelled(_ count: Int) -> String { "显示已取消任务（\(count)）" }
    static let projectHint = "选择文件夹汇总项目，选择项目关联文档。"
    static let read = "读取 OmniFocus", refresh = "刷新 OmniFocus"
    static let refreshPaused = "自动刷新已暂停。"
    static let automaticSymbol = "clock.arrow.circlepath"
    static let calendar = PlanPolicy.calendar

    @MainActor static var size: CGSize {
        guard let rect = NSApp?.keyWindow?.contentView?.bounds, rect.width >= Desktop.minSize.width else { return base }
        return CGSize(width: Swift.min(max.width, Swift.max(min.width, rect.width - margin * 2)),
                      height: Swift.min(max.height, Swift.max(min.height, rect.height - topHeight)))
    }
}

/// Measure only the leading shortcuts. The chooser must still fit when
/// selected projects move out of the visible prefix.
enum PlanProjectStrip {
    static func chooserTitle(_ title: String, hidden: Int) -> String {
        hidden > .zero ? "\(title) · \(hidden)" : "\(title)…"
    }

    static func limit(for buckets: [PlanBucket], selected: Set<String>, width: CGFloat,
                      spacing: CGFloat, plain: Bool) -> Int {
        guard width.isFinite, width > .zero, spacing.isFinite, spacing >= .zero,
              !buckets.isEmpty else { return .zero }
        let body = NSFont.preferredFont(forTextStyle: .body)
        let label = plain ? body : NSFont.preferredFont(forTextStyle: .callout)
        let caption = NSFont.preferredFont(forTextStyle: .caption1)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: caption.pointSize, weight: .regular)
        func measure(_ text: String, _ font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        var used = CGFloat.zero
        var hidden = selected.count
        var fitting = 0
        for (index, bucket) in buckets.prefix(PlannerLayout.previewLimit).enumerated() {
            if index > .zero { used += spacing }
            used += MistLayout.interval * 2 + MistLayout.verticalInset
            if bucket.pinned { used += label.pointSize + MistLayout.verticalInset }
            used += min(PlannerLayout.projectLabelWidth, measure(bucket.label, label)) + measure(String(bucket.count), digits)
            if used > width { break }
            if selected.contains(bucket.id) { hidden -= 1 }
            let count = index + 1
            let more = count < buckets.count
                ? spacing + measure(chooserTitle(PlannerLayout.moreGroups, hidden: hidden), body) : .zero
            if used + more <= width { fitting = count }
        }
        return fitting
    }
}

private struct PlanRequest: Equatable {
    let version: UUID
    let restricted: Bool
    let filter: PlanFilter
    let omniEnabled: Bool
    let projectDisplay: PlanProjectDisplay
    let calendarEnabled: Bool
    let calendarRevision: UUID
}

private enum PlanDialog: Identifiable {
    case move(GanttMove, project: String)
    case weekOmniMove(WeekDragProposal)
    case dayOmniTime(DayTimelineTimeProposal)
    case dayMorning
    case dayEvening
    case creation(PlanCreationRequest)
    case editor(PlanItem, PlanItem?)
    case omni(OmniEditDraft)
    case settings(PlanTagTree)
    case groups([PlanBucket])
    case customer
    case workScope(PlanWorkScope.Input, readOnly: Bool = false)
    case report(PlanProjection, PlanRequest, PlanGroup)
    case workload(WorkloadInput)
    case workDay(WorkDayInput)
    case workWeek(WorkWeekInput)
    case week(Date)
    case syncDetails

    var id: String {
        switch self {
        case .move(let move, _): move.id.uuidString
        case .weekOmniMove(let proposal): "week-omni-move-" + proposal.id.uuidString
        case .dayOmniTime(let proposal): "day-omni-time-" + proposal.id.uuidString
        case .dayMorning: "day-morning"
        case .dayEvening: "day-evening"
        case .creation(let request): request.id.uuidString
        case .editor(let item, _): "plan-editor-" + item.id.uuidString
        case .omni(let draft): "omni-editor-" + (draft.id ?? draft.values.parentID ?? draft.version.uuidString)
        case .settings: "plan-settings"
        case .groups: "plan-filter"
        case .customer: CustomerUI.title
        case .workScope(let input, _): input.id.uuidString
        case .report: "plan-report"
        case .workload(let input): input.id.uuidString
        case .workDay: WorkDayUI.dialog
        case .workWeek: WorkWeekUI.dialog
        case .week: "week-center"
        case .syncDetails: "omni-sync-details"
        }
    }
}

struct PlanCenter: View {
    private enum Section { case calendar, gantt, projects, today }
    private typealias Layout = PlannerLayout
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    private let seed: PlanItem?
    private let size: CGSize
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paperStyle) private var paperStyle
    @UIState private var filter: PlanFilter
    @UIState private var result: PlanProjection?
    @UIState private var rendered: PlanRequest?
    @UIState private var dialog: PlanDialog?
    @UIState private var inlineEntry: InlineTaskEntry?
    @UIState private var inlinePreparation: UUID?
    private var entering: Bool { inlineEntry != nil || inlinePreparation != nil }
    private var supportsInline: Bool {
        viewingProjects || viewingToday || (viewingCalendar && filter.scope != .month && filter.scope != .review)
    }
    private var inlineAccess: InlineTaskAccess? {
        inlineEntry.map { InlineTaskAccess(entry: $0, submit: submitInline, cancel: cancelInline) }
    }
    @UIState private var workUndo: PlanWorkScope.Undo?
    @UIState private var pendingFolder: (input: PlanWorkScope.Input, folder: OmniCatalog.Folder)?
    @UIState private var ganttZoom = GanttZoom.day
    @UIState private var ganttSelection = GanttSelection()
    @AppStorage(GanttVisibility.storageKey) private var ganttHidden = ""
    @UIState private var reportDraft: Document?
    @UIState private var openedSeed = false
    @UIState private var problem: String?
    @UIState private var feedback: String?
    @UIState private var associationFailed = false
    @UIState private var confirmSync = false
    @UIState private var confirmClear = false
    @UIState private var pendingRegroup: GanttRegroup?
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    private let completionWriter: OmniTaskWriter
    private let completionReader: OmniPlanReader
    private var completing: Bool { writes.pendingCompletion != nil }
    private var completion: OmniCompletionAccess {
        OmniCompletionAccess(enabled: model.omniEnabled, catalog: store.catalog,
                             pending: writes.pendingCompletion, requiresRefresh: sync.requiresRefresh, items: store.items)
    }
    private var importing: Bool { sync.reading != nil }
    @UIState private var section: Section
    @UIState private var todayFilter = OmniTodayIndex.Filter()
    @UIState private var todayScope = OmniTodayScope.all
    @AppStorage(PlanCreationUI.showOriginsKey) private var showOrigins = false
    @UIState private var createdID: UUID?
    @UIState private var ganttAnchor = GanttScrollAnchor()
    @UIState private var createdToday: UUID?
    @UIState private var revealTask: UUID?
    @UIState private var projectEntry: String?
    @UIState private var projectSources = CustomerSources.omni
    @AppStorage("PaperIsle.week.backlogOpen") private var backlogPreferredOpen = true
    @AppStorage("PaperIsle.day.mode") private var dayMode = "list"
    @AppStorage("PaperIsle.day.backlogOpen") private var dayBacklogOpen = true
    @AppStorage("PaperIsle.week.mode") private var weekMode = "columns"
    @UIState private var narrowBacklogOpen = false
    @UIState private var backlogFilter: WeekBacklogModel.Filter = .unscheduled
    @UIState private var backlogQuery = ""
    @UIState private var capacityPopover = false
    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var calendarRevision = UUID()
    @UIState private var calendarSpans: [CalendarBusySpan] = []
    private var busySpans: [CalendarBusySpan] { includeCalendar && CalendarBusyFeed.readable ? calendarSpans : [] }
    @UIState private var dragSession = UUID()
    @UIState private var activeDraggedItem: PlanItem?
    @UIState private var focusedTaskID: UUID?
    @UIState private var quickRescheduleTarget: PlanItem?
    @UIState private var quickMoveToast: (token: PlanStore.QuickMoveUndo, message: String, canEditReason: Bool)?
    private var isWideForBacklog: Bool { size.width >= WeekBacklogModel.wideThreshold }
    private var backlogVisible: Bool {
        filter.scope == .week && (isWideForBacklog ? backlogPreferredOpen : narrowBacklogOpen)
    }
    private var viewingProjects: Bool { section == .projects && model.omniEnabled }
    private var viewingToday: Bool { section == .today && model.omniEnabled }
    private var viewingGantt: Bool { section == .gantt }
    private var ganttContext: PlanWorkScope.GanttContext? {
        viewingGantt ? .init(filter: filter, zoom: ganttZoom, selection: ganttSelection) : nil
    }
    private var viewingCalendar: Bool { !viewingProjects && !viewingToday && !viewingGantt }

    init(model: Workspace, seed: PlanItem? = nil, size: CGSize? = nil, filter: PlanFilter = PlanFilter(),
         startToday: Bool = false,
         completionWriter: OmniTaskWriter = OmniTaskWriter(), completionReader: OmniPlanReader = OmniPlanReader()) {
        self.model = model
        self.store = model.plans
        self.sync = model.omniRefresh
        self.writes = model.omniWrites
        self.completionWriter = completionWriter
        self.completionReader = completionReader
        self.seed = seed
        self.size = size ?? Layout.size
        _filter = State(initialValue: filter)
        _todayFilter = State(initialValue: .init(customer: filter.customer))
        _section = State(initialValue: startToday && seed == nil && model.omniEnabled ? .today : .calendar)
    }

    private var request: PlanRequest {
        PlanRequest(version: store.generation, restricted: store.preferences.workScope.active,
                    filter: filter, omniEnabled: model.omniEnabled,
                    projectDisplay: model.appearance.projectDisplay, calendarEnabled: includeCalendar,
                    calendarRevision: calendarRevision)
    }
    private var group: PlanGroup { store.preferences.group }
    private var plain: Bool { paperStyle == .plain }
    private var compact: Bool { size.width < Layout.workArea }
    private var compactHeader: Bool { size.width < Layout.base.width }
    private var activeCustomer: OmniCustomerScope? {
        guard model.omniEnabled, !viewingProjects else { return nil }
        if viewingToday {
            return todayFilter.folderID.map {
                OmniCustomerScope(folderID: $0, projectID: todayFilter.projectID, tagID: todayFilter.tagID,
                                  sources: todayFilter.sources)
            }
        }
        return filter.customer
    }

    private var canShowSnapshot: Bool {
        if request.restricted || rendered?.restricted == true { return rendered == request }
        guard filter.customer != nil || rendered?.filter.customer != nil else { return true }
        return rendered == request
    }
    // The sync sheet is a live, read-only view. Opening it during an import
    // must not cancel the import or prevent an explicitly requested retry.
    private var blocksSync: Bool {
        if entering || confirmClear || pendingRegroup != nil || pendingFolder != nil || (seed != nil && !openedSeed) { return true }
        if case .syncDetails = dialog { return false }
        return dialog != nil
    }

    @ViewBuilder private var sectionContent: some View {
        if let issue = store.issue {
            VStack(spacing: Layout.gap) {
                BlankState(symbol: "externaldrive.badge.exclamationmark", title: "计划归档不可用", detail: issue)
                Button("重新载入") { store.reload() }
            }
        } else if viewingGantt {
            GanttView(store: store, filter: $filter, zoom: $ganttZoom, selection: $ganttSelection,
                      omniEnabled: model.omniEnabled, protectedRoots: { model.shelves.map(\.library.root) + [Desktop.home] }, edit: edit, workAction: ganttWork,
                      create: { day, projects in
                          create(.init(version: store.generation, day: day, filter: filter, ganttProjects: projects))
                      }, createdID: createdID, creationVisibility: creationVisibility,
                      anchor: ganttAnchor, move: previewMove,
                      moveFourWay: previewFourWayMove, regroup: previewRegroup,
                      revealDocument: reveal)
                .disabled(importing)
        } else if viewingToday {
            OmniTodayView(store: store, filter: $todayFilter, scope: $todayScope, created: $createdToday,
                          completion: completion,
                          edit: edit, toggle: toggle, write: compose, locate: locate,
                          read: { confirmSync = true }, open: openInOmni, reveal: reveal,
                          createdOutside: { creationOutside() })
                .disabled(importing)
        } else if viewingProjects {
            OmniProjectsView(model: model, store: store, edit: edit, read: { confirmSync = true }, write: compose,
                             reveal: $revealTask, completion: completion, toggleTask: toggle,
                             initialFolderID: projectEntry, initialSources: projectSources, openFolder: openFolder,
                             createdID: createdID, creationVisibility: creationVisibility,
                             sourcesChanged: { projectSources = $0 }, folderChanged: { projectEntry = $0 },
                             detailed: { compose($0, detailed: true) })
                .disabled(importing)
        } else if let result, canShowSnapshot {
            content(result).disabled(importing || rendered != request)
        } else if let problem {
            BlankState(symbol: "exclamationmark.circle", title: "无法显示计划", detail: problem)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    var body: some View {
        VStack(spacing: .zero) {
            Group {
                if viewingCalendar { header } else { projectHeader }
            }.disabled(entering)
            if !plain { Divider() }
            if let activeCustomer {
                CustomerScopeBar(store: store, scope: activeCustomer, showConditions: !viewingToday,
                                 choose: { dialog = .customer }, clear: { setCustomer(nil) },
                                 open: { showProjects(activeCustomer.folderID) }, switchSources: switchSources)
                    .disabled(entering || importing || store.issue != nil)
            }
            sectionContent
            .environment(\.inlineTask, inlineAccess)
            .disabled(inlinePreparation != nil)
            .environment(\.planInsertion, insertionAction)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(plain ? Ink.sheet : Ink.paper)
            if let inlineEntry {
                InlineTaskBar(entry: inlineEntry, cancel: cancelInline)
            } else if inlinePreparation != nil {
                ProgressView(InlinePlanUI.preparing).controlSize(.small).frame(height: Layout.footer)
            } else {
                footer
            }
        }
        .disabled(completing)
        .interactiveDismissDisabled(completing || entering)
        .frame(width: size.width, height: size.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .onReceive(CalendarBusyFeed.changes) { _ in
            if includeCalendar { calendarRevision = UUID() }
        }
        .task(id: viewingCalendar ? request : nil) {
            if viewingCalendar { await load(request) }
        }
        .onAppear {
            model.editingPlan = blocksSync
            model.plannerVisible = true
        }
        .onChange(of: sync.reading) { _, state in
            if state != nil { clearFeedback() }
        }
        .onChange(of: store.generation) { _, version in
            if workUndo?.version != version { workUndo = nil }
            if quickMoveToast?.token.version != version { quickMoveToast = nil }
            activeDraggedItem = nil
            dragSession = UUID()
        }
        .task(id: quickMoveToast?.token.version) {
            guard let version = quickMoveToast?.token.version else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if quickMoveToast?.token.version == version { quickMoveToast = nil }
        }
        .task(id: createdID) {
            guard let id = createdID, viewingCalendar else { return }
            do { try await Task.sleep(for: PlanCreationUI.highlightDuration) } catch { return }
            if createdID == id { createdID = nil }
        }
        .onChange(of: section) { _, current in
            createdID = nil
            if current != .today { createdToday = nil }
            if current != .gantt {
                ganttZoom = .day
                ganttSelection = GanttSelection()
                pendingFolder = nil
            }
        }
        .onChange(of: model.omniEnabled) { _, enabled in
            if case .workload = dialog { dialog = nil }
            workUndo = nil
            if !enabled {
                if !viewingGantt { section = .calendar }
                todayFilter = .init()
                todayScope = .all
                revealTask = nil
                projectEntry = nil
                projectSources = .omni
                if filter.customer != nil { setCustomer(nil) }
                if case .customer = dialog { dialog = nil }
                confirmSync = false
                confirmClear = false
                if case .syncDetails = dialog { dialog = nil }
                if filter.source == .omniFocus { filter.source = nil }
            }
        }
        .onChange(of: blocksSync) { _, blocked in
            model.editingPlan = blocked
        }
        .onDisappear {
            inlinePreparation = nil
            model.plannerVisible = false
            sync.plannerClosed()
            model.editingPlan = false
        }
        .sheet(item: $quickRescheduleTarget) { target in
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                Text("快速改期 · \(target.title)").font(.headline).lineLimit(1)
                Divider()
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    QuickRescheduleMenuContent(item: target, today: .now) { day, reason in
                        quickRescheduleTarget = nil
                        handleQuickReschedule(target, to: day, reason: reason)
                    }
                }
                .buttonStyle(.plain)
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
        .onKeyPress(phases: .down) { press in
            handlePlannerKeyPress(press)
        }
        .sheet(item: $dialog, onDismiss: openReportDraft) { active in
            sheet(active).paperTint()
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
        .alert("从 OmniFocus 读取计划", isPresented: $confirmSync) {
            Button(Layout.cancel, role: .cancel) {}
            Button("读取并更新") { refreshManually() }
        } message: { Text(Layout.refreshNotice + (store.catalog == nil ? Layout.upgrade : "")) }
        .alert("清除 OmniFocus 计划副本？", isPresented: $confirmClear) {
            Button(Layout.cancel, role: .cancel) {}
            Button("清除副本", role: .destructive) {
                perform {
                    guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
                    try model.configureExtensions { try $0.setRefresh(.manual) }
                    try store.clearRemote()
                    filter.customer = nil
                    projectEntry = nil
                    projectSources = .omni
                    createdToday = nil
                    todayFilter = .init()
                    todayScope = .all
                    filter.source = nil
                    filter.selected.removeAll()
                    feedback = "已清除本机 OmniFocus 计划副本。"
                }
            }
        } message: {
            Text(Layout.clearNotice + (store.preferences.workScope.requiresCatalog ? Layout.Work.clearNotice : ""))
        }
    }

    @ViewBuilder private func sheet(_ active: PlanDialog) -> some View {
        switch active {
        case .move(let change, let project):
            GanttMoveSheet(model: model, change: change, project: project, anchor: ganttAnchor,
                           writer: completionWriter, reader: completionReader) { outcome in
                dialog = nil
                switch outcome {
                case .local, .synced:
                    createdID = change.item.id
                    feedback = outcome == .synced ? PlanCreationUI.synced : GanttMoveUI.saved
                case .unknown(let message):
                    problem = message
                }
            }
        case .weekOmniMove(let proposal):
            let canWrite = model.omniEnabled && store.catalog?.supportsWriting == true && !sync.requiresRefresh
            WeekOmniMoveSheet(proposal: proposal, canWriteRemote: canWrite, onLocal: { reason in
                dialog = nil
                commitQuickMove(proposal, reason: reason)
            }, onRemote: {
                dialog = nil
                openRemoteWeekMove(proposal)
            })
        case .dayOmniTime(let proposal):
            let canWrite = model.omniEnabled && store.catalog?.supportsWriting == true && !sync.requiresRefresh
            DayOmniTimeBlockSheet(proposal: proposal, canWriteRemote: canWrite, onLocal: {
                dialog = nil
                commitLocalTimeBlock(proposal)
            }, onRemote: { syncDuration in
                dialog = nil
                openRemoteTimeBlock(proposal, syncDuration: syncDuration)
            })
        case .dayMorning:
            DayMorningSheet(store: store, today: filter.focus, filter: filter,
                            catalog: model.omniEnabled ? store.catalog : nil, busy: busySpans) { msg in
                dialog = nil
                feedback = msg
            }
        case .dayEvening:
            let canReport = model.omniEnabled && store.catalog != nil && store.lastSync != nil && !sync.requiresRefresh
            DayEveningSheet(store: store, today: filter.focus, filter: filter,
                            catalog: model.omniEnabled ? store.catalog : nil,
                            canOpenWorkDay: canReport, openWorkDayReport: {
                showWorkDay(OmniTodayIndex.Filter(customer: filter.customer))
            }) { msg in
                dialog = nil
                feedback = msg
            }
        case .creation(let input):
            PlanCreationView(model: model, request: input, finish: finishCreation)
                .environment(\.planInsertion, insertionAction).id(input.id)
        case let .editor(item, old):
            PlanEditor(model: model, item: item, original: old, write: compose, navigate: edit) { saved in
                dialog = nil
                guard let saved else { feedback = "已移除本机计划。"; return }
                if old == nil { finishCreation(saved, nil); return }
                if viewingCalendar, filter.customer?.sources == .omni, saved.origin != .omniFocus {
                    feedback = CustomerUI.localSaved
                    return
                }
                if viewingCalendar, filter.customer?.sources == .all {
                    do {
                        var destination = filter
                        guard try destination.revealCreated(saved, catalog: store.catalog, items: store.items,
                                                            preferences: store.preferences) else {
                            feedback = PlanCreationUI.outside
                            return
                        }
                        if old?.planned != saved.planned { filter = destination }
                    } catch { feedback = PlanCreationUI.unlocated; return }
                } else if viewingCalendar && old?.planned != saved.planned {
                    filter.revealSchedule(of: saved, catalog: model.omniEnabled ? store.catalog : nil, items: store.items)
                }
                if saved.origin == .omniFocus, old?.key != saved.key {
                    feedback = saved.key == nil ? Layout.unlinked : Layout.linked
                } else {
                    feedback = "已保存到本机计划。"
                }
            }.environment(\.planInsertion, insertionAction).id(item.id)
        case .omni(let draft):
            OmniTaskEditor(model: model, draft: draft) { outcome in
                dialog = nil
                switch outcome {
                case .saved(let item):
                    if draft.id == nil { finishCreation(item, nil); return }
                    let moved = draft.before?.parentID != item.remoteID.flatMap { store.catalog?.parents[$0] }
                    if viewingProjects && (draft.before?.projectID != item.project?.id || moved) {
                        revealTask = item.id
                    } else if viewingCalendar && (moved || draft.before?.planned != item.remoteID.flatMap({ store.catalog?.plannedDates?[$0] })) {
                        filter.source = nil
                        filter.revealSchedule(of: item, catalog: store.catalog, items: store.items)
                    }
                    feedback = PlanCreationUI.synced
                case .needsRefresh(let message):
                    problem = message
                }
            }.environment(\.planInsertion, insertionAction).id(draft.version)
        case .settings(let tree):
            PlanTagSettings(store: store, tree: tree)
        case .workScope(let input, let readOnly):
            PlanWorkScopeSheet(input: input, current: currentWork(input), readOnly: readOnly) { preview in
                guard !readOnly else { throw PlanWorkScope.stale }
                guard !importing, !writes.busy else { throw OmniWritePolicy.busy }
                workUndo = try input.apply(preview, to: store, omniEnabled: model.omniEnabled,
                                           hidden: ganttHidden, gantt: ganttContext)
                feedback = Layout.Work.saved
            }
        case .groups(let buckets):
            PlanGroupChooser(group: group, buckets: buckets, selected: $filter.selected)
        case .customer:
            OmniCustomerSheet(store: store, current: activeCustomer) { scope in
                setCustomer(scope)
                dialog = nil
            }
        case .workload(let input):
            WorkloadSheet(store: store, input: input, size: size, edit: edit)
        case .week(let date):
            WeekCenter(model: model, focus: date, onNote: acceptReportDraft)
        case .syncDetails:
            OmniSyncDetailView(model: model) { id in
                dialog = nil
                locate(id)
            }
        case let .report(snapshot, input, grouping):
            PlanReportSheet(model: model, page: snapshot, filter: input.filter, group: grouping,
                            version: input.version, onNote: acceptReportDraft)
        case .workDay(let input):
            PlanReportSheet(model: model, workDay: input, onNote: acceptReportDraft)
        case .workWeek(let input):
            PlanReportSheet(model: model, workWeek: input, onNote: acceptReportDraft)
        }
    }

    private func acceptReportDraft(_ draft: Document) {
        reportDraft = draft
        dialog = nil
    }

    private func openReportDraft() {
        guard let draft = reportDraft else { return }
        reportDraft = nil
        guard case .planner = model.panel, !model.inProgress,
              let personal = model.writable.first(where: { $0.mode == .local }) else {
            problem = Layout.noteUnavailable
            return
        }
        model.openEditor(personal.library, draft, [])
    }

    private var sectionTitle: String {
        if viewingGantt { return GanttUI.title }
        if viewingToday { return todayFilter.sources == .all ? OmniTodayUI.shortTitle : OmniTodayUI.title }
        return projectEntry == nil ? Layout.projectTitle : CustomerUI.workspace
    }

    private var projectHeader: some View {
        HStack(spacing: Layout.gap) {
            Button { section = .calendar; clearFeedback() } label: {
                Label(Layout.back, systemImage: Layout.backIcon)
            }.buttonStyle(.plain).foregroundStyle(Ink.accent)
            Divider().frame(height: Layout.Plain.compactTitle)
            Text(sectionTitle)
                .font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            if viewingProjects, projectEntry != nil { workloadButton }
            workButton
            if viewingToday || viewingGantt { folderButton }
            if viewingGantt && filter.customer == nil { sourceMenu }
            if viewingToday, store.catalog?.supportsWriting == true, !sync.requiresRefresh {
                Button(action: createOmniTask) {
                    Label(OmniTodayUI.newTask, systemImage: OmniTodayUI.add)
                }
                .disabled(importing || store.issue != nil)
                .help(activeCustomer == nil ? OmniTodayUI.createHint : PlanCreationUI.chooseWithin)
                .contextMenu {
                    Button(InlinePlanUI.detail) { compose(todayFilter.newTask(at: .now), detailed: true) }
                }
                .themedPrimary()
            }
            if plain { closeButton.paperAction(primary: false) } else { closeButton }
        }
        .padding(.horizontal, Layout.margin).frame(height: Layout.topHeight).background(Ink.sheet)
    }

    private func manageWork() {
        clearFeedback()
        dialog = .workScope(.init(store: store, omniEnabled: model.omniEnabled,
                                  hidden: ganttHidden, gantt: ganttContext))
    }

    private func currentWork(_ input: PlanWorkScope.Input) -> Bool {
        input.isCurrent(store: store, omniEnabled: model.omniEnabled, hidden: ganttHidden, gantt: ganttContext)
    }

    private func ganttWork(_ action: GanttWorkAction, id: String, listing: GanttListing, version: UUID) {
        guard viewingGantt, dialog == nil, pendingFolder == nil, !confirmSync, !confirmClear else { return }
        perform {
            guard !importing, !writes.busy else { throw OmniWritePolicy.busy }
            guard store.generation == version, store.issue == nil else { throw PlanWorkScope.stale }
            let proposal = try action.proposal(for: id, in: listing, initial: store.preferences.workScope)
            let input = PlanWorkScope.Input(store: store, omniEnabled: model.omniEnabled, hidden: ganttHidden,
                                            gantt: ganttContext, proposed: proposal.draft)
            if let folderID = proposal.confirmFolder {
                guard model.omniEnabled, let folder = store.catalog?.folders.first(where: { $0.id == folderID })
                else { throw PlanWorkScope.unavailable }
                pendingFolder = (input, folder)
            } else {
                dialog = .workScope(input, readOnly: action == .preview)
            }
            PlanArchivePolicy.log.info("Gantt work scope requested, folder=\(action == .folder), readOnly=\(action == .preview)")
        }
    }

    private var workButton: some View {
        let active = store.preferences.workScope.active
        let title = active ? Layout.Work.active : Layout.Work.title
        let symbol = active ? Layout.Work.selectedIcon : Layout.Work.icon
        return Button(action: manageWork) {
            ViewThatFits(in: .horizontal) {
                if !compactHeader || !viewingCalendar {
                    Label(Layout.Work.title, systemImage: symbol).fixedSize()
                }
                Image(systemName: symbol)
            }
        }
        .buttonStyle(.plain).foregroundStyle(active ? Ink.accent : Ink.secondary)
        .accessibilityLabel(title).help(title + PlanReport.Format.separator + Layout.Work.hint)
        .disabled(importing || writes.busy || store.issue != nil)
    }

    private func restoreWork() {
        guard let undo = workUndo, !importing, !writes.busy else { return }
        perform {
            do {
                try undo.restore(in: store)
                workUndo = nil
                feedback = Layout.Work.restored
            } catch {
                workUndo = nil
                PlanArchivePolicy.log.warning("Rejected work scope undo")
                throw error
            }
        }
    }

    @ViewBuilder private var folderButton: some View {
        if model.omniEnabled && store.catalog != nil && activeCustomer == nil {
            Button { dialog = .customer } label: {
                if compactHeader && viewingCalendar { Image(systemName: CustomerUI.icon) }
                else { Label(CustomerUI.title, systemImage: CustomerUI.icon) }
            }
            .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
            .accessibilityLabel(CustomerUI.title).help(CustomerUI.title + PlanReport.Format.separator + CustomerUI.views)
            .disabled(importing || store.issue != nil)
        }
    }

    private var header: some View {
        HStack(spacing: MistLayout.gap) {
            if plain {
                Text(PlanPolicy.groupLabel)
                    .font(.system(size: compact ? Layout.Plain.compactTitle : Layout.Plain.title, weight: .semibold))
                    .fixedSize().accessibilityAddTraits(.isHeader)
            } else {
                Label(PlanPolicy.groupLabel, systemImage: PlanPolicy.symbol)
                    .font(.title3.weight(.semibold)).fixedSize()
                if !compactHeader { Spacer(minLength: .zero) }
            }
            if filter.scope != .unscheduled {
                if plain {
                    period
                    returnToDate.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                } else {
                    period.padding(.horizontal, MistLayout.buttonInset).mistCapsule()
                    returnToDate
                }
            }
            Spacer(minLength: .zero)
            workButton
            folderButton
            Picker("计划视图", selection: $filter.scope) {
                ForEach(PlanScope.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
                .frame(width: compactHeader ? Layout.compactPicker : Layout.pickerWidth)
            Button {
                clearFeedback()
                section = .gantt
            } label: {
                if compactHeader { Image(systemName: GanttUI.icon) }
                else { Label(GanttUI.title, systemImage: GanttUI.icon) }
            }
            .fixedSize().help(GanttUI.title).accessibilityLabel(GanttUI.title)
            .disabled(importing || store.issue != nil)
            if plain {
                createButton.paperAction().fixedSize()
                closeButton.paperAction(primary: false).fixedSize()
            } else {
                createButton.mistPrimaryAction()
                closeButton
            }
        }
        .padding(.horizontal, Layout.margin)
        .frame(height: Layout.topHeight)
        .background {
            if plain { Ink.sheet }
            else { LinearGradient(colors: [Ink.sidebar, Ink.chrome, Ink.paper], startPoint: .topLeading, endPoint: .bottomTrailing) }
        }
        .onChange(of: filter.scope) { _, _ in
            filter.reviewDay = false
            if createdID == nil { clearFeedback() }
        }
        .onChange(of: filter.focus) { _, _ in if createdID == nil { clearFeedback() } }
    }

    private var shortPeriod: String {
        let cal = Layout.calendar
        func date(_ date: Date, year: Bool) -> String {
            let components: [Calendar.Component] = year ? [.year, .month, .day] : [.month, .day]
            return components.map { String(cal.component($0, from: date)) }.joined(separator: Layout.dateSeparator)
        }
        switch filter.scope {
        case .month, .unscheduled: return filter.title
        case .day: return date(filter.focus, year: true)
        case .week, .review:
            if filter.isDailyReview { return date(filter.focus, year: true) }
            let first = filter.interval.start
            guard let last = cal.date(byAdding: .day, value: Layout.previousDay, to: filter.interval.end) else {
                return filter.title
            }
            let cross = !cal.isDate(first, equalTo: last, toGranularity: .year)
            return date(first, year: cross || !cal.isDate(first, equalTo: .now, toGranularity: .year))
                + Layout.rangeSeparator + date(last, year: cross)
        }
    }

    private var period: some View {
        HStack(spacing: MistLayout.compact) {
            IconButton("chevron.left", "上一时段") { shift(-1) }.disabled(filter.shifting(-1) == nil)
            ViewThatFits(in: .horizontal) {
                Text(filter.title).fixedSize()
                Text(shortPeriod)
            }.fontWeight(.medium).lineLimit(PlanCalendarLayout.secondaryLines)
                .minimumScaleFactor(plain ? Layout.Plain.periodScale : Layout.periodScale)
                .help(filter.title).accessibilityLabel(filter.title)
            IconButton("chevron.right", "下一时段") { shift(1) }.disabled(filter.shifting(1) == nil)
        }
    }

    @ViewBuilder private var returnToDate: some View {
        if filter.isDailyReview {
            Button("整周") { filter.reviewDay = false }.help("返回整周复盘")
        } else {
            Button("今天") { filter.focus = Layout.calendar.startOfDay(for: .now) }
        }
    }

    private var createButton: some View {
        Button { add(filter.scope == .unscheduled ? nil : filter.focus) } label: {
            Label(PlanCreationUI.add, systemImage: OmniTodayUI.add)
        }
        .disabled(importing || store.issue != nil)
        .contextMenu {
            if supportsInline {
                Button(InlinePlanUI.detail) {
                    create(.init(version: store.generation, day: filter.scope == .unscheduled ? nil : filter.focus,
                                 filter: filter), detailed: true)
                }
            }
        }
    }

    private var closeButton: some View {
        Button("完成") { if !entering { dismiss() } }.keyboardShortcut(entering ? nil : .cancelAction)
    }

    private func content(_ page: PlanProjection) -> some View {
        let catalog = model.omniEnabled ? store.catalog : nil
        let dragAccess = GanttMove.Access(catalog: catalog, items: store.items)
        let weekStart = filter.interval.start
        let focusItems = filter.scope == .week
            ? WeekFocusModel.resolved(for: weekStart, preferences: store.preferences, items: store.items)
            : []
        let backlogItems = filter.scope == .week
            ? (try? WeekBacklogModel.items(
                in: store.items, weekStart: weekStart, today: .now,
                filter: backlogFilter, query: backlogQuery, catalog: catalog,
                preferences: store.preferences, planFilter: filter,
                dependencies: store.dependencies
            )) ?? []
            : []
        let carryoverItems = filter.scope == .day
            ? (try? DayRoutineModel.carryover(
                in: store.items, today: filter.focus, catalog: catalog,
                preferences: store.preferences, filter: filter
            )) ?? []
            : []
        let urgentItems = filter.scope == .day && dayMode == "timeline"
            ? ((try? DayRoutineModel.morningSuggestions(
                in: store.items, today: filter.focus, catalog: catalog,
                preferences: store.preferences, filter: filter
            )) ?? []).map(\.item)
            : []
        let collapseDay = store.preferences.collapseDaySummary != false
        return VStack(spacing: Layout.gap) {
            filters(page, backlogCount: backlogItems.count).disabled(entering)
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
            TimelineView(.everyMinute) { time in
                if filter.scope == .day && dayMode == "timeline", let dayPage = page.days.first {
                    DayTimelineView(
                        date: dayPage.date, today: time.date, dayItems: dayPage.items,
                        allItems: store.items, carryoverItems: carryoverItems, urgentItems: urgentItems,
                        catalog: catalog, dependencies: store.dependencies,
                        settings: store.preferences.effectiveCapacity, busy: busySpans,
                        dragAccess: dragAccess, storeGeneration: store.generation,
                        edit: edit, toggle: toggle,
                        focus: { startFocus($0) },
                        createAt: { day, clock in createTimedTask(day: day, clock: clock) },
                        commitBlock: { handleTimeBlockProposal($0) },
                        showBacklog: dayBacklogOpen && size.width >= 940
                    )
                } else if filter.scope == .week && weekMode == "grid" {
                    WeekTimeGridView(
                        days: page.days, today: time.date, allItems: store.items,
                        catalog: catalog, dependencies: store.dependencies,
                        settings: store.preferences.effectiveCapacity, busy: busySpans,
                        dayCapacities: page.dayCapacities, dragAccess: dragAccess,
                        storeGeneration: store.generation, availableWidth: size.width,
                        selectDay: { showDayTimeline($0) }, edit: edit, toggle: toggle,
                        focus: { startFocus($0) },
                        createAt: { day, clock in createTimedTask(day: day, clock: clock) },
                        commitBlock: { handleTimeBlockProposal($0) }
                    )
                } else {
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
                            today: time.date, catalog: catalog, dependencies: store.dependencies,
                            allItems: store.items, dragAccess: dragAccess, dragSession: dragSession,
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

    private func filters(_ page: PlanProjection, backlogCount: Int) -> some View {
        let limit = size.width >= Layout.workArea ? Layout.previewLimit : Layout.previewLimit - 2
        let spacing = plain ? Layout.Plain.filterSpacing : MistLayout.gap
        return HStack(spacing: spacing) {
            Menu {
                ForEach(PlanGroup.allCases) { option in
                    Button {
                        guard option != group else { return }
                        perform {
                            var next = store.preferences
                            next.group = option
                            try store.configure(next)
                            filter.selected.removeAll()
                        }
                    } label: {
                        if group == option { Label(option.label, systemImage: "checkmark") }
                        else { Text(option.label) }
                    }
                }
                if model.omniEnabled, store.catalog != nil {
                    Divider()
                    Button(CustomerUI.title) { dialog = .customer }
                }
            } label: { Text("按" + group.label) }.planMenu(plain: plain)
            pill("全部", page.count, selected: page.selected.isEmpty) { filter.selected.removeAll() }
            if group == .project {
                if !page.buckets.isEmpty {
                    // Keep a single set of controls. A dynamic ForEach of alternative
                    // button rows in ViewThatFits can cycle when macOS asks for AXChildren.
                    GeometryReader { area in
                        let limit = PlanProjectStrip.limit(for: page.buckets, selected: page.selected,
                                                           width: area.size.width, spacing: spacing, plain: plain)
                        HStack(spacing: spacing) {
                            choices(page, limit: limit)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(height: Layout.stripHeight)
                    }
                } else {
                    Spacer(minLength: .zero)
                }
                projectDisplayMenu
            } else {
                choices(page, limit: limit)
                Spacer(minLength: .zero)
            }
            if filter.scope != .review && (model.omniEnabled || !store.dependencies.isEmpty) {
                Button {
                    filter.hideUnavailable.toggle()
                } label: {
                    Image(systemName: filter.hideUnavailable ? "eye.slash.fill" : "eye")
                        .foregroundStyle(filter.hideUnavailable ? Ink.accent : Ink.secondary)
                }
                .buttonStyle(.plain)
                .help(filter.hideUnavailable ? "已隐藏不可用任务（推迟/阻塞/暂停）" : "隐藏不可用任务（推迟/阻塞/暂停）")
                .accessibilityLabel(filter.hideUnavailable ? "显示不可用任务" : "隐藏不可用任务")
            }
            if filter.scope == .day {
                Picker("日视图模式", selection: $dayMode) {
                    Text("清单").tag("list")
                    Text("时间轴").tag("timeline")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                if dayMode == "timeline" && size.width >= 940 {
                    Button { dayBacklogOpen.toggle() } label: {
                        Image(systemName: "sidebar.left")
                            .foregroundStyle(dayBacklogOpen ? Ink.accent : Ink.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("展开或收起时间轴待排栏")
                }
                Button("早规划") { dialog = .dayMorning }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                Button("今日收尾…") { dialog = .dayEvening }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
            }
            if filter.scope == .week {
                Picker("周视图模式", selection: $weekMode) {
                    Text("任务列").tag("columns")
                    Text("时间网格").tag("grid")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                if weekMode == "columns" {
                    Button(action: toggleBacklogRail) {
                        HStack(spacing: MistLayout.verticalInset) {
                            Image(systemName: "sidebar.right")
                            if !compact { Text("待排栏") }
                            if backlogCount > .zero {
                                Text("\(backlogCount)").font(.caption.monospacedDigit())
                            }
                        }
                        .font(.callout)
                        .padding(.horizontal, MistLayout.gap)
                        .frame(height: Layout.stripHeight)
                        .foregroundStyle(backlogVisible ? Ink.sheet : Ink.primary)
                        .background(backlogVisible ? Ink.accent : Ink.sheet, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(backlogVisible ? Ink.accent : Ink.edge, lineWidth: MistLayout.separator)
                        }
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("展开或收起右侧待排任务栏")
                }
            }
            if includeCalendar {
                IconButton(CalendarBusyFeed.readable ? "calendar.badge.clock" : "calendar.badge.exclamationmark",
                           CalendarBusyFeed.readable ? "刷新日历忙碌时段" : "检查日历读取权限") {
                    if CalendarBusyFeed.readable {
                        NotificationCenter.default.post(name: CalendarBusyFeed.refresh, object: nil)
                    } else {
                        capacityPopover = true
                    }
                }
            }
            Button { capacityPopover.toggle() } label: {
                Image(systemName: "gauge.with.dots.needle.33percent")
                    .foregroundStyle(store.preferences.capacitySettings != nil ? Ink.accent : Ink.secondary)
            }
            .buttonStyle(.plain)
            .help("每日容量与工作时段设置")
            .accessibilityLabel("每日容量设置")
            .popover(isPresented: $capacityPopover) {
                PlanCapacityPopover(store: store) { capacityPopover = false }
            }
            IconButton("slider.horizontal.3", "标签显示设置") { dialog = .settings(page.tree) }
            if filter.customer == nil { sourceMenu }
        }
        .frame(height: Layout.stripHeight)
    }

    private var sourceMenu: some View {
        Menu {
            Button("全部来源") { filter.source = nil; filter.selected.removeAll() }
            Divider()
            ForEach(PlanOrigin.allCases.filter { $0 != .omniFocus || model.omniEnabled }) { origin in
                Button(origin.label) { filter.source = origin; filter.selected.removeAll() }
            }
        } label: {
            Text(filter.source?.label ?? "全部来源")
        }.planMenu(plain: plain)
    }

    private var projectDisplayMenu: some View {
        Menu {
            Picker(PlanProjectDisplay.label, selection: $model.appearance.projectDisplay) {
                ForEach(PlanProjectDisplay.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }.pickerStyle(.inline)
        } label: {
            Text(PlanProjectDisplay.label)
        }
        .planMenu(plain: plain)
        .help(Layout.projectDisplayHelp)
        .accessibilityValue(model.appearance.projectDisplay.title)
    }

    @ViewBuilder private func choices(_ page: PlanProjection, limit: Int) -> some View {
        let visible = page.buckets.prefix(limit)
        ForEach(visible) { choice in
            pill(choice.label, choice.count, selected: page.selected.contains(choice.id), pin: choice.pinned,
                 project: group == .project) {
                if filter.selected.remove(choice.id) == nil { filter.selected.insert(choice.id) }
            }
            .help(choice.displayPath + Layout.unionHint)
            .accessibilityLabel(Text(verbatim: choice.displayPath))
            .accessibilityValue(Text(String(choice.count)))
        }
        let showTags = group == .tag && !page.chooserBuckets.isEmpty
        if showTags || page.buckets.count > limit {
            let others = page.selected.subtracting(visible.map(\.id))
            let title = showTags ? Layout.tagChooser : Layout.moreGroups
            Button(PlanProjectStrip.chooserTitle(title, hidden: others.count)) { dialog = .groups(page.chooserBuckets) }
                .foregroundStyle(others.isEmpty ? Ink.secondary : Ink.accent).buttonStyle(.plain).fixedSize()
                .help(showTags ? Layout.tagChooserHelp : title)
        }
    }

    private func pill(_ label: String, _ count: Int, selected: Bool, pin: Bool = false,
                      project: Bool = false, action: @escaping () -> Void) -> some View {
        let width = project ? Layout.projectLabelWidth : (label.count > Layout.compactLabelLength ? Layout.pillLabelWidth : nil)
        let active = plain ? Ink.primary : Ink.accent
        return Button(action: action) {
            HStack(spacing: MistLayout.verticalInset) {
                if pin { Image(systemName: "pin.fill").font(.caption2) }
                Text(verbatim: label).lineLimit(1)
                    .truncationMode(project ? .middle : .tail)
                    .frame(maxWidth: width)
                Text("\(count)").font(.caption.monospacedDigit()).fixedSize()
                    .foregroundStyle(plain ? (selected ? Ink.sheet.opacity(Layout.Plain.countTint) : Ink.secondary)
                                           : (selected ? Ink.sheet : Ink.primary))
            }.font(plain ? .body : .callout)
                .padding(.horizontal, MistLayout.interval).frame(height: Layout.stripHeight)
                .foregroundStyle(selected ? Ink.sheet : Ink.primary)
                .background(selected ? active : Ink.sheet, in: Capsule())
                .overlay { Capsule().strokeBorder(selected ? active : Ink.edge, lineWidth: MistLayout.separator) }
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var reportPage: PlanProjection? {
        guard !importing, store.issue == nil, rendered == request, let result,
              result.stats.hasReportRows else { return nil }
        return result
    }

    private var cancellationVisibility: Binding<Bool> {
        Binding(get: { filter.showCancelled }, set: { visible in
            clearFeedback()
            filter.showCancelled = visible
            PlanArchivePolicy.log.info("Calendar cancellation visibility changed, visible \(visible, privacy: .public)")
        })
    }

    private var cancellationAction: String? {
        guard store.issue == nil, filter.scope != .review, rendered == request, let result else { return nil }
        if filter.showCancelled { return Layout.hideCancelled }
        guard result.hiddenCancelled > .zero else { return nil }
        return Layout.revealCancelled(result.hiddenCancelled)
    }

    private var workloadButton: some View {
        Button(action: showWorkload) {
            if viewingCalendar && compact && model.omniEnabled {
                Image(systemName: WorkloadUI.symbol)
            } else {
                Label(WorkloadUI.entry, systemImage: WorkloadUI.symbol)
            }
        }
        .fixedSize().accessibilityLabel(WorkloadUI.entry)
        .help(viewingProjects ? WorkloadUI.customerHelp : WorkloadUI.entryHelp)
        .disabled(importing || writes.busy || store.issue != nil)
    }

    private func showWorkload() {
        perform {
            guard !importing, !writes.busy, dialog == nil else { throw OmniWritePolicy.busy }
            let selection: PlanFilter
            if viewingProjects {
                guard let projectEntry else { throw OmniFolderIndex.unavailable }
                let customer = OmniCustomerScope(folderID: projectEntry, sources: projectSources)
                selection = PlanFilter(customer: customer)
            } else {
                guard viewingCalendar else { throw PlanArchivePolicy.stale }
                selection = filter
            }
            dialog = .workload(try WorkloadInput(store: store, filter: selection, omniEnabled: model.omniEnabled))
        }
    }

    private var reportButton: some View {
        Button {
            guard let snapshot = reportPage else { return }
            clearFeedback()
            dialog = .report(snapshot, request, group)
        } label: {
            Label(Layout.report, systemImage: Layout.reportIcon)
        }
        .fixedSize()
        .disabled(reportPage == nil)
        .help(reportPage == nil ? Layout.emptyReport : Layout.reportHint)
    }

    private var workReportButtons: some View {
        let ready = store.catalog != nil && store.lastSync != nil
        return Group {
            Button { showWorkDay(todayFilter) } label: {
                Label(WorkDayUI.entry, systemImage: Layout.reportIcon)
            }.help(ready && !sync.requiresRefresh ? WorkDayUI.entryHelp : WorkDayInput.unavailable.message)
            Button { showWorkWeek(todayFilter) } label: {
                Label(WorkWeekUI.entry, systemImage: WorkWeekUI.symbol)
            }.help(ready && !sync.requiresRefresh ? WorkWeekUI.entryHelp : WorkWeekInput.unavailable.message)
        }
        .fixedSize()
        .disabled(!ready || importing || writes.busy || sync.requiresRefresh || store.issue != nil)
    }

    private var footer: some View {
        HStack(spacing: MistLayout.interval) {
            if model.omniEnabled && !viewingProjects {
                Button { showProjects(activeCustomer?.folderID) } label: {
                    Label(Layout.projects, systemImage: Layout.projectIcon)
                }.fixedSize().disabled(importing || store.issue != nil).help(Layout.projectTitle)
            }
            if model.omniEnabled && viewingCalendar {
                Button { clearFeedback(); section = .today } label: {
                    Label(OmniTodayUI.shortTitle, systemImage: OmniTodayUI.icon)
                }.fixedSize().disabled(importing || store.issue != nil).help(OmniTodayUI.hint)
            }
            if completing {
                ProgressView().controlSize(.small)
                Text(OmniCompletionAccess.saving)
            } else if importing {
                ProgressView().controlSize(.small)
                Text("正在读取 OmniFocus…")
                Button("取消读取") {
                    sync.cancel()
                    feedback = "已取消读取，保留上次计划。" + (sync.paused ? Layout.refreshPaused : "")
                }
            } else if let problem {
                Text(problem).foregroundStyle(.red).lineLimit(2).help(problem)
            } else if let error = sync.failure {
                Text(error).foregroundStyle(.red).lineLimit(2).help(error)
            } else if let feedback {
                Text(feedback).foregroundStyle(Ink.accent).help(feedback)
            } else if sync.paused {
                Text(Layout.refreshPaused)
            } else if viewingProjects {
                Text(Layout.projectHint)
            } else if viewingGantt {
                Text(GanttUI.hint).help(GanttUI.progressHint)
            } else if viewingToday {
                let includesInbox = todayFilter.folderID == nil && store.preferences.workScope.includedFolders.isEmpty
                Text(includesInbox ? OmniTodayUI.footer : CustomerUI.todayHint).help(OmniTodayUI.hint)
            } else if filter.scope == .review {
                Text("按最初计划日复盘 · 任务详情保留改期日期与原因")
            } else if let action = cancellationAction {
                Button(action) { cancellationVisibility.wrappedValue.toggle() }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).help(Layout.cancellationHelp)
                if !compact && !model.omniEnabled { Text(Layout.compactHint) }
            } else if filter.scope == .unscheduled {
                Text("没有计划日的任务 · 点标题排期，截止日期单独保留")
            } else if store.items.allSatisfy(\.missing) {
                Text(Layout.empty)
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(Layout.calendarHint).fixedSize()
                    Text(Layout.compactHint).fixedSize()
                    Image(systemName: WorkloadUI.details).help(Layout.calendarHint).accessibilityLabel(Layout.calendarHint)
                }
            }
            Spacer(minLength: .zero)
            if workUndo?.version == store.generation {
                Button(action: restoreWork) {
                    ViewThatFits(in: .horizontal) {
                        Label(Layout.Work.undo, systemImage: Layout.Work.undoIcon).fixedSize()
                        Image(systemName: Layout.Work.undoIcon)
                    }
                }
                .accessibilityLabel(Layout.Work.undo).help(Layout.Work.undo)
                .disabled(importing || writes.busy || store.issue != nil)
            }
            if viewingToday { workReportButtons }
            if model.omniEnabled {
                Button { dialog = .syncDetails } label: {
                    if let date = store.lastSync, !compact, !importing, !viewingCalendar || size.width > Layout.base.width {
                        Label(OmniSyncUI.shortTitle + OmniSyncUI.separator + date.formatted(TaskPanelLayout.date),
                              systemImage: OmniSyncUI.symbol)
                    } else {
                        Label(OmniSyncUI.shortTitle, systemImage: OmniSyncUI.symbol)
                    }
                }
                .buttonStyle(.plain).fixedSize().foregroundStyle(Ink.accent)
                .accessibilityLabel(OmniSyncUI.title)
                .help(OmniSyncUI.entryHint)
            }
            if viewingCalendar {
                workloadButton
                if filter.customer == nil {
                    Button {
                        clearFeedback()
                        dialog = .week(filter.scope == .unscheduled ? Date.now : filter.focus)
                    } label: { Label(Layout.weekCenter, systemImage: Layout.weekSymbol) }
                    .fixedSize().help(Layout.weekHelp).disabled(importing || store.issue != nil)
                }
                if compact && model.omniEnabled {
                    reportButton.labelStyle(.iconOnly)
                } else { reportButton }
            }
            if model.omniEnabled {
                Button { confirmSync = true } label: {
                    Label(store.lastSync == nil ? Layout.read : Layout.refresh,
                          systemImage: model.extensions.refresh == .manual || sync.paused
                            ? "arrow.triangle.2.circlepath" : Layout.automaticSymbol)
                }.fixedSize().disabled(!sync.canStartManual || store.issue != nil)
            }
            Menu {
                if viewingCalendar || (viewingProjects && projectEntry != nil) {
                    Button(WorkloadUI.entry, action: showWorkload)
                        .disabled(importing || writes.busy || store.issue != nil)
                }
                Button(Layout.Work.title, action: manageWork)
                    .disabled(writes.busy || store.issue != nil)
                if workUndo?.version == store.generation {
                    Button(Layout.Work.undo, action: restoreWork)
                        .disabled(writes.busy || store.issue != nil)
                }
                Divider()
                if (viewingGantt || (viewingCalendar && filter.scope != .review)) && filter.customer?.sources != .all {
                    Toggle(PlanCreationUI.showOrigins, isOn: $showOrigins)
                }
                if viewingCalendar && filter.scope != .review {
                    Toggle(Layout.showCancelled, isOn: cancellationVisibility)
                        .help(Layout.cancellationHelp).disabled(store.issue != nil)
                    Divider()
                }
                if model.omniEnabled {
                    Button(OmniSyncUI.title) { dialog = .syncDetails }
                    if !viewingProjects && !viewingGantt {
                        Button(viewingToday ? OmniTodayUI.newTask : OmniTodayUI.newOther, action: createOmniTask)
                            .disabled(store.issue != nil || sync.requiresRefresh || store.catalog?.supportsWriting != true)
                            .help(activeCustomer == nil ? OmniTodayUI.createHint : PlanCreationUI.chooseWithin)
                    }
                }
                Button(OmniSyncUI.reload) { clearFeedback(); store.reload() }
                if model.omniEnabled {
                    Button("清除 OmniFocus 计划副本…", role: .destructive) { confirmClear = true }
                        .disabled(store.lastSync == nil || store.issue != nil)
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("计划数据管理").disabled(importing)
        }.font(.callout).foregroundStyle(Ink.secondary).lineLimit(1)
            .padding(.horizontal, Layout.margin).frame(height: Layout.footer).background(plain ? Ink.sheet : Ink.paper)
    }

    private func setCustomer(_ scope: OmniCustomerScope?) {
        clearFeedback()
        filter.setCustomer(scope)
        todayFilter = .init(customer: scope)
        todayScope = .all
        createdID = nil
        createdToday = nil
        PlanArchivePolicy.log.info("Planner folder filter active=\(scope != nil, privacy: .public)")
    }

    private func switchSources(_ sources: CustomerSources) {
        guard let scope = activeCustomer, scope.sources != sources, dialog == nil, !importing else { return }
        perform {
            guard try store.catalog?.contains(scope) == true else { throw OmniFolderIndex.unavailable }
            // Keep each view's query and grouping intact. A change of origin
            // cannot clear a restrictive project or tag to reveal more rows.
            if filter.customer?.folderID == scope.folderID {
                filter.customer?.sources = sources
                filter.source = sources.planOrigin
            }
            if todayFilter.folderID == scope.folderID { todayFilter.sources = sources }
            createdID = nil
            createdToday = nil
            PlanArchivePolicy.log.info("Customer sources changed, mixed=\(sources == .all, privacy: .public)")
        }
    }

    private func showProjects(_ folderID: String?) {
        clearFeedback()
        revealTask = nil
        projectSources = folderID == nil ? .omni : activeCustomer?.sources ?? .omni
        projectEntry = folderID
        section = .projects
    }

    private func openFolder(_ folderID: String, _ destination: OmniFolderDestination, _ sources: CustomerSources) {
        let scope = OmniCustomerScope(folderID: folderID, sources: sources)
        perform {
            guard model.omniEnabled, !importing, try store.catalog?.contains(scope) == true
            else { throw OmniFolderIndex.unavailable }
            switch destination {
            case .calendar:
                setCustomer(scope)
                section = .calendar
            case .gantt:
                setCustomer(scope)
                section = .gantt
            case .today:
                setCustomer(scope)
                section = .today
            case .report:
                showWorkDay(.init(customer: scope))
            case .workWeek:
                showWorkWeek(.init(customer: scope))
            }
        }
    }

    private func showWorkDay(_ selection: OmniTodayIndex.Filter) {
        perform {
            guard model.omniEnabled, !importing, !writes.busy, !sync.requiresRefresh else {
                throw WorkDayInput.unavailable
            }
            dialog = .workDay(try WorkDayInput(store: store, filter: selection, shelves: model.shelves))
        }
    }

    private func showWorkWeek(_ selection: OmniTodayIndex.Filter) {
        perform {
            guard model.omniEnabled, !importing, !writes.busy, !sync.requiresRefresh,
                  store.issue == nil else { throw WorkWeekInput.unavailable }
            dialog = .workWeek(try WorkWeekInput(store: store, filter: selection))
        }
    }

    private func clearFeedback() { problem = nil; feedback = nil }

    private func previewMove(_ item: PlanItem, day: Date, version: UUID, project: String) {
        guard viewingGantt, dialog == nil, !confirmClear, !confirmSync else { return }
        perform {
            guard !importing, !writes.busy, !model.inProgress else { throw OmniWritePolicy.busy }
            if item.origin == .omniFocus {
                guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
                guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            }
            let change = try GanttMove(item: item, target: day, version: version, store: store)
            createdID = nil
            dialog = .move(change, project: project)
            PlanArchivePolicy.log.info("Gantt move preview opened, external=\(item.origin == .omniFocus)")
        }
    }

    private func previewRegroup(_ item: PlanItem, key: String, version: UUID) {
        guard viewingGantt, dialog == nil, pendingRegroup == nil, !confirmClear, !confirmSync else { return }
        perform {
            guard !importing, !writes.busy, !model.inProgress else { throw OmniWritePolicy.busy }
            let change = try GanttRegroup(item: item, key: key, version: version, store: store, omniEnabled: model.omniEnabled)
            if item.origin == .omniFocus {
                guard model.omniEnabled, !sync.requiresRefresh else { throw OmniWritePolicy.pending }
                dialog = .omni(try change.remoteDraft(in: store))
            } else {
                pendingRegroup = change
            }
        }
    }

    private func previewFourWayMove(_ item: PlanItem, target: GanttFourWayTarget, version: UUID, project: String) {
        guard viewingGantt, dialog == nil, !confirmClear, !confirmSync else { return }
        perform {
            guard !importing, !writes.busy, !model.inProgress else { throw OmniWritePolicy.busy }
            if item.origin == .omniFocus {
                guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
                guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            }
            let change = try GanttMove(
                item: item, target: target.targetDay, version: version, store: store,
                kind: target.kind, targetDurationDays: target.newDurationDays
            )
            createdID = nil
            dialog = .move(change, project: project)
            PlanArchivePolicy.log.info("Gantt 4-way move opened, kind=\(String(describing: target.kind), privacy: .public)")
        }
    }

    private func perform(_ work: () throws -> Void) {
        clearFeedback()
        do { try work() } catch { problem = error.localizedDescription }
    }

    private func shift(_ steps: Int) {
        if let date = filter.shifting(steps) { filter.focus = date }
    }

    private func showDay(_ date: Date) { filter.selectDay(date) }

    private var insertionAction: PlanInsertionAction {
        PlanInsertionAction(external: model.omniEnabled && store.catalog?.supportsWriting == true &&
                            !sync.requiresRefresh, submit: insert)
    }

    private func insert(_ anchor: PlanItem, kind: PlanInsertion) {
        guard !associationFailed else { return }
        guard !importing, !writes.busy, store.issue == nil, store.items.contains(anchor),
              insertionAction.allows(anchor) else { problem = PlanArchivePolicy.stale.message; return }
        if supportsInline && dialog == nil {
            startInline(.init(version: store.generation, day: anchor.planned,
                              filter: viewingCalendar ? filter : PlanFilter(),
                              insertion: LocalInsertion(anchor: anchor, kind: kind)))
        } else if anchor.origin == .omniFocus {
            compose(kind == .child ? .child(anchor) : .sibling(anchor))
        } else {
            create(.init(version: store.generation, day: anchor.planned,
                         filter: viewingCalendar ? filter : PlanFilter(),
                         insertion: LocalInsertion(anchor: anchor, kind: kind)))
        }
    }

    private func create(_ request: PlanCreationRequest, detailed: Bool = false) {
        guard !entering else { return }
        if supportsInline && !detailed && request.seed == nil && dialog == nil {
            startInline(request)
            return
        }
        clearFeedback()
        guard !importing, !writes.busy else { problem = OmniWritePolicy.busy.message; return }
        createdID = nil
        dialog = .creation(request)
    }

    private func startInline(_ request: PlanCreationRequest, continuing: Bool = false) {
        guard !entering, dialog == nil, !importing, !writes.busy, store.issue == nil,
              !model.inProgress, request.version == store.generation else {
            problem = OmniWritePolicy.busy.message
            return
        }
        if !continuing { clearFeedback(); createdID = nil; createdToday = nil }
        inlinePreparation = request.id
        let items = store.items, catalog = store.catalog, preferences = store.preferences
        let pending = sync.requiresRefresh, enabled = model.omniEnabled
        let initialSection = section
        Task { @MainActor in
            let job = Task.detached(priority: .userInitiated) {
                try InlineTaskDraft.prepare(request, items: items, preferences: preferences, catalog: catalog,
                                            enabled: enabled, pending: pending)
            }
            defer { if inlinePreparation == request.id { inlinePreparation = nil } }
            do {
                let prepared = try await job.value
                guard inlinePreparation == request.id else { return }
                guard request.version == store.generation, store.issue == nil, section == initialSection,
                      dialog == nil, !importing, !writes.busy, enabled == model.omniEnabled,
                      !prepared.useOmni || !sync.requiresRefresh else { throw PlanArchivePolicy.stale }
                inlineEntry = InlineTaskEntry(prepared)
                PlanWorkflow.log.debug("Opened inline task, external=\(prepared.useOmni), depth=\(prepared.depth)")
            } catch {
                guard inlinePreparation == request.id else { return }
                problem = (continuing ? InlinePlanUI.noNext : "") + error.localizedDescription
                PlanWorkflow.log.warning("Could not prepare inline task, continued=\(continuing)")
            }
        }
    }

    private func cancelInline(_ entry: InlineTaskEntry) {
        guard inlineEntry === entry, !entry.busy else { return }
        inlineEntry = nil
        PlanWorkflow.log.debug("Cancelled uncommitted inline task")
    }

    private func submitInline(_ entry: InlineTaskEntry, _ more: Bool) {
        guard inlineEntry === entry, !entry.busy else { return }
        let draft = entry.draft
        if draft.title.clean.isEmpty && draft.note.isEmpty { cancelInline(entry); return }
        entry.busy = true
        entry.issue = nil
        Task { @MainActor in
            guard inlineEntry === entry else { return }
            do {
                guard !importing, !writes.busy, dialog == nil, !model.inProgress,
                      store.issue == nil, draft.version == store.generation else { throw PlanArchivePolicy.stale }
                let saved: PlanItem
                if draft.useOmni {
                    let remote = try draft.checkedOmni()
                    switch try await InlineOmniWrite.submit(remote, model: model, writer: completionWriter,
                                                            reader: completionReader) {
                    case .saved(let verified):
                        saved = verified
                    case .needsRefresh(let message):
                        inlineEntry = nil
                        problem = message
                        return
                    }
                } else {
                    saved = try draft.saveLocal(store: store, enabled: model.omniEnabled)
                }
                inlineEntry = nil
                finishCreation(saved, nil)
                // A read-back can reorder rows or move one outside the active filter.
                // Follow the confirmed identity only. Never submit the previous draft again.
                if more && (createdID == saved.id || createdToday == saved.id) {
                    startInline(.init(version: store.generation, day: saved.planned,
                                      filter: viewingCalendar ? filter : PlanFilter(),
                                      insertion: LocalInsertion(anchor: saved, kind: .sibling)), continuing: true)
                }
            } catch {
                entry.issue = error.localizedDescription
                entry.busy = false
                entry.focus = UUID()
                PlanWorkflow.log.warning("Inline task rejected, external=\(draft.useOmni)")
            }
        }
    }

    private func add(_ date: Date?) {
        create(.init(version: store.generation, day: date, filter: filter))
    }

    private func createOmniTask() {
        if viewingToday {
            compose(todayFilter.newTask(at: .now))
        } else {
            create(.init(version: store.generation, day: filter.scope == .unscheduled ? nil : filter.focus,
                         filter: filter, preferOmni: true))
        }
    }

    // The destination may be outside a date or project filter after the
    // refreshed list is projected. Stop only a not-yet-typed continuation.
    private func creationOutside() {
        if let entry = inlineEntry, entry.anchor != nil, !entry.busy,
           entry.draft.title.isEmpty, entry.draft.note.isEmpty {
            inlineEntry = nil
        }
        inlinePreparation = nil
        feedback = PlanCreationUI.outside
    }

    private func creationVisibility(_ id: UUID, _ visible: Bool) {
        guard createdID == id else { return }
        if !visible { creationOutside() }
        createdID = nil
    }

    private func finishCreation(_ item: PlanItem?, _ issue: String?) {
        dialog = nil
        problem = issue
        guard let item else { return }
        associationFailed = issue != nil
        let remote = item.origin == .omniFocus
        feedback = remote ? PlanCreationUI.synced : PlanCreationUI.saved
        PlanWorkflow.log.info("Created task, external=\(remote), linked=\(item.key != nil)")
        if viewingProjects || viewingToday {
            let sources = viewingToday ? todayFilter.sources : projectSources
            guard sources.includes(item.origin) else { feedback = PlanCreationUI.localOnly; return }
            if viewingToday { createdToday = item.id }
            else { createdID = item.id }
        } else if viewingGantt {
            createdID = item.id
        } else {
            do {
                if try filter.revealCreated(item, catalog: model.omniEnabled ? store.catalog : nil,
                                            items: store.items, preferences: store.preferences) {
                    createdID = item.id
                } else {
                    feedback = !remote && filter.customer?.sources == .omni ? PlanCreationUI.localOnly : PlanCreationUI.outside
                }
            } catch {
                PlanWorkflow.log.error("Saved task could not be located in the calendar")
                feedback = PlanCreationUI.unlocated
            }
        }
    }

    private func compose(_ target: OmniEditTarget) {
        compose(target, detailed: false)
    }

    private func compose(_ target: OmniEditTarget, detailed: Bool) {
        guard !entering else { return }
        switch target {
        case .create(let project):
            create(.init(version: store.generation, day: nil, projectID: project, preferOmni: true), detailed: detailed)
            return
        case let .scheduled(project, tag, date, folder, required, ids):
            guard ids?.isEmpty != true, !required || folder != nil || ids != nil || project != nil else {
                problem = OmniWritePolicy.missingProject.message
                return
            }
            let sources = viewingProjects ? projectSources : activeCustomer?.sources ?? .omni
            let scope = folder.map { OmniCustomerScope(folderID: $0, projectID: project, tagID: tag, sources: sources) }
            create(.init(version: store.generation, day: date, filter: PlanFilter(customer: scope),
                         ganttProjects: ids ?? [], projectID: project, tagID: tag, preferOmni: true), detailed: detailed)
            return
        case let .today(project, tag, date):
            create(.init(version: store.generation, day: date, filter: PlanFilter(customer: activeCustomer),
                         projectID: project, tagID: tag, preferOmni: true), detailed: detailed)
            return
        case .child(let anchor) where supportsInline && dialog == nil && !detailed:
            insert(anchor, kind: .child)
            return
        case .sibling(let anchor) where supportsInline && dialog == nil && !detailed:
            insert(anchor, kind: .sibling)
            return
        case .child, .sibling, .edit: break
        }
        perform {
            guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
            guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            guard !importing, !model.omniWrites.busy else { throw OmniWritePolicy.busy }
            let work = try store.preferences.workScope.resolve(catalog: store.catalog)
            let draft = try OmniEditDraft(target: target, catalog: store.catalog, items: store.items,
                                          version: store.generation, work: work)
            dialog = .omni(draft)
        }
    }

    private func edit(_ item: PlanItem) {
        clearFeedback()
        dialog = .editor(item, item)
    }

    private func toggle(_ item: PlanItem) {
        if item.origin == .omniFocus {
            Task { @MainActor in await toggleExternal(item) }
            return
        }
        perform {
            let next = try PlanWorkflow.updating(item, status: item.status == .done ? .todo : .done)
            try store.save(next, replacing: item)
        }
    }

    private func toggleExternal(_ item: PlanItem) async {
        guard !importing, !writes.busy, !completing, !model.inProgress, dialog == nil,
              !confirmClear, !confirmSync, model.omniEnabled, store.issue == nil else { return }
        clearFeedback()
        defer { model.updateOmniRefresh() }
        do {
            let outcome = try await writes.toggleCompletion(item, store: store, preferences: { model.extensions },
                                                            sync: sync, writer: completionWriter, reader: completionReader) {
                model.taskLinks.reload()
                if let issue = model.taskLinks.issue { throw Problem(issue) }
                return model.taskLinks.items
            }
            switch outcome {
            case .saved(let saved):
                if saved.remoteID != item.remoteID {
                    feedback = OmniWritePolicy.completedOnce
                } else {
                    feedback = saved.status == .done ? OmniCompletionAccess.finished : OmniCompletionAccess.reopened
                }
            case .needsRefresh(let message):
                problem = message
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func reveal(_ item: PlanItem) {
        if item.key != nil { perform { try model.revealPlan(item) }; return }
        openInOmni(item)
    }

    private func locate(_ id: UUID) {
        guard model.omniEnabled, store.items.contains(where: { $0.id == id && !$0.missing && $0.origin == .omniFocus })
        else { problem = OmniWritePolicy.unavailable.message; return }
        clearFeedback()
        projectEntry = nil
        projectSources = .omni
        section = .projects
        revealTask = id
    }

    private func openInOmni(_ item: PlanItem) {
        Task {
            do {
                guard store.items.contains(item) else { throw PlanArchivePolicy.stale }
                try store.checkRevision(store.generation)
                try await model.openOmni(item)
            }
            catch { problem = error.localizedDescription }
        }
    }

    private func toggleBacklogRail() {
        if isWideForBacklog { backlogPreferredOpen.toggle() }
        else { narrowBacklogOpen.toggle() }
    }

    private func setDaySummaryCollapsed(_ collapsed: Bool) {
        perform {
            var next = store.preferences
            next.collapseDaySummary = collapsed ? nil : false
            try store.configure(next)
        }
    }

    private func showDayTimeline(_ date: Date) {
        dayMode = "timeline"
        filter.selectDay(date)
    }

    private func startFocus(_ item: PlanItem) {
        model.startFocusSession(item, returnFilter: filter)
    }

    private func handleQuickReschedule(_ item: PlanItem, to target: Date?, reason: String) {
        guard dialog == nil, !importing, !writes.busy, store.issue == nil else { return }
        perform {
            let token = try store.quickMove(item, to: target, reason: reason, version: store.generation)
            let dest = target.map { $0.formatted(Desktop.dateFormat) } ?? "未排期"
            quickMoveToast = (token, "已将「\(item.title)」调整至 \(dest)", item.original != nil)
        }
    }

    private func handlePlannerKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard !entering, dialog == nil, quickRescheduleTarget == nil, !importing, !writes.busy,
              store.issue == nil else { return .ignored }
        if NSApp.keyWindow?.firstResponder is NSTextView { return .ignored }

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

        guard viewingCalendar, let rows = result?.rows, !rows.isEmpty else {
            if viewingCalendar && filter.scope == .day {
                if press.key == .leftArrow { shift(-1); return .handled }
                if press.key == .rightArrow { shift(1); return .handled }
            }
            return .ignored
        }

        let currentIndex = focusedTaskID.flatMap { id in rows.firstIndex { $0.id == id } }
        let currentItem = currentIndex.map { rows[$0] }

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
        case .return:
            if let item = currentItem { edit(item); return .handled }
        default:
            break
        }

        if lower == "r", let item = currentItem, item.status == .todo || item.status == .doing, !item.missing {
            quickRescheduleTarget = item
            return .handled
        }
        if lower == "f", let item = currentItem, !item.missing {
            if filter.scope == .day && item.status != .done {
                startFocus(item)
                return .handled
            } else if filter.scope == .week && item.status.countsAsWork {
                toggleWeeklyFocus(item, weekStart: filter.interval.start)
                return .handled
            }
        }
        return .ignored
    }

    private func createTimedTask(day: Date, clock: PlanClock?) {
        if let clock {
            let seed = PlanItem(title: "", planned: PlanPolicy.calendar.startOfDay(for: day), plannedClock: clock)
            dialog = .editor(seed, nil)
        } else {
            add(day)
        }
    }

    private func handleTimeBlockProposal(_ proposal: DayTimelineTimeProposal) {
        guard dialog == nil, !importing, !writes.busy, store.issue == nil else { return }
        if proposal.item.origin == .omniFocus {
            dialog = .dayOmniTime(proposal)
        } else {
            commitLocalTimeBlock(proposal)
        }
    }

    private func commitLocalTimeBlock(_ proposal: DayTimelineTimeProposal) {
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

    private func openRemoteTimeBlock(_ proposal: DayTimelineTimeProposal, syncDuration: Bool) {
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

    private func toggleWeeklyFocus(_ item: PlanItem, weekStart: Date) {
        perform {
            let added = try store.toggleWeeklyFocus(item.id, weekStart: weekStart)
            feedback = added ? "已设为本周重点。" : "已取消本周重点。"
        }
    }

    private func handleWeekDrop(_ payload: PlanDragPayload, targetDay: Date, access: GanttMove.Access) {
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

    private func commitQuickMove(_ proposal: WeekDragProposal, reason: String) {
        perform {
            let token = try store.quickMove(proposal.item, to: proposal.targetDay, reason: reason, version: proposal.version)
            let canEdit = proposal.item.original != nil
            quickMoveToast = (token, "已将「\(proposal.item.title)」移至 \(proposal.targetDay.formatted(Desktop.dateFormat))", canEdit)
        }
    }

    private func undoQuickMove() {
        guard let toast = quickMoveToast else { return }
        perform {
            try store.undoQuickMove(toast.token)
            quickMoveToast = nil
            feedback = "已撤销排期移动。"
        }
    }

    private func updateQuickMoveReason(_ reason: String) {
        guard let toast = quickMoveToast else { return }
        perform {
            let updated = try store.updateQuickMoveReason(toast.token, reason: reason)
            quickMoveToast = (updated, toast.message, toast.canEditReason)
            feedback = "已更新改期原因。"
        }
    }

    private func openRemoteWeekMove(_ proposal: WeekDragProposal) {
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

    private func load(_ input: PlanRequest) async {
        guard store.issue == nil else { return }
        let prefs = store.preferences, items = store.items, deps = store.dependencies
        let catalog = input.omniEnabled ? store.catalog : nil
        var libraries = [UUID: String]()
        for shelf in model.shelves { libraries[shelf.id] = shelf.displayName }
        let work = Task.detached(priority: .userInitiated) {
            let spans = input.calendarEnabled && input.filter.scope != .unscheduled
                ? CalendarBusyFeed.read(input.filter.interval) : []
            let projection = try PlanProjection.make(items: items, preferences: prefs, filter: input.filter, libraries: libraries, catalog: catalog,
                                    projectDisplay: input.projectDisplay, dependencies: deps, busy: spans)
            return (projection, spans)
        }
        do {
            let (output, spans) = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, request == input else { return }
            calendarSpans = spans
            result = output
            rendered = input
            PlanArchivePolicy.log.debug("Calendar ready, group=\(prefs.group.rawValue, privacy: .public), shortcuts=\(output.buckets.count), selected=\(output.selected.count)")
            if output.selected != filter.selected { filter.selected = output.selected }
            if !openedSeed, let seed {
                openedSeed = true
                if seed.origin == .omniFocus {
                    guard model.omniEnabled, let id = seed.remoteID, seed.key != nil,
                          let task = items.first(where: { $0.id == seed.id && $0.remoteID == id && $0.key == seed.key })
                    else { problem = TaskLinkArchivePolicy.stale.message; return }
                    edit(task)
                } else if let existing = PlanWorkflow.existing(seed, items: items) { edit(existing) }
                else if seed.origin == .local {
                    create(.init(version: store.generation, day: seed.planned, filter: filter, seed: seed))
                } else { dialog = .editor(seed, nil) }
            }
        } catch is CancellationError {} catch {
            guard request == input else { return }
            problem = error.localizedDescription
            result = nil
        }
    }

    private func refreshManually() {
        guard sync.canStartManual, store.issue == nil, model.omniEnabled else { return }
        clearFeedback()
        sync.startManual { summary in
            feedback = summary.message
        }
    }
}

private extension View {
    @ViewBuilder func planMenu(plain: Bool) -> some View {
        if plain {
            menuStyle(.borderlessButton).foregroundStyle(Ink.secondary).fixedSize()
        } else {
            fixedSize()
        }
    }
}
