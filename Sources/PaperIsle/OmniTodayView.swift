import AppKit
import SwiftUI
import IsleCore
import IslePlanning
import OSLog

enum OmniTodayUI {
    static let agendaWidth: CGFloat = 302, splitMinimum: CGFloat = 790, splitHeight: CGFloat = 438, compactStamp: CGFloat = 82
    static let locateTime = "在右侧时间轴定位", dragHelp = "拖到右侧空档，核对后排期"
    static let following = "随上级", milestone = "里程碑"
    static let collapse = "收起时间轴", expand = "展开时间轴", agendaIcon = "sidebar.right"
    static let shortTitle = "今日任务", title = "OmniFocus 今日任务"
    static let icon = "calendar.day.timeline.left", add = "plus", newTask = "新建今日任务"
    static let newOther = "新建 OmniFocus 任务…", highlightDuration = Duration.seconds(3)
    static let hint = "汇总今天的计划与截止、进行中、逾期、上次未完成和今日完成任务。每项只列一次。"
    static let localCreation = "预填今天的日期和选中的项目、标签，默认新建纸屿本地任务。"
    static let addLocal = "新建本地任务"
    static let markdownCreation = "Markdown 待办从文章导入。新任务将保存到纸屿本地，保留当前筛选。"
    static let createdLocal = "已保存到纸屿本地。当前仅显示 Markdown 待办。"
    static let segmentHeight: CGFloat = 244
    static let minimumParts = 2
    static let createHint = "预填今天的计划时间和已选项目、标签。在允许使用收件箱时，未选项目的任务放入收件箱。"
    static let footer = "按任务去重 · 完成按实际日期 · 用时只计今天"
    static let group = "任务范围", allProjects = "全部项目", allTags = "全部标签"
    static let chooseProject = "folder", chooseTag = "tag", chevron = "chevron.down"
    static let search = "搜索任务、项目或标签", queryHelp = "输入任务名、父任务名、项目或标签路径"
    static let clear = "清除搜索", reset = "清除筛选", resetIcon = "arrow.counterclockwise"
    static let resetScoped = "清除项目、标签、搜索和状态筛选，保留当前文件夹"
    static let filterWidth: CGFloat = 112, tabs: CGFloat = 218, searchWidth: CGFloat = 244
    static let searchMinimum: CGFloat = 142, projectWidth: CGFloat = 206
    static let timestampWidth: CGFloat = 123, actionWidth: CGFloat = 110, customerActionWidth: CGFloat = 48
    static let progressWidth: CGFloat = 54
    static let rowHeight: CGFloat = 55, groupHeight: CGFloat = 36, titleLines = 2, line = 1
    static let placeholder = "尚未读取 OmniFocus", loadHint = "读取项目、标签和任务后，可在这里查看今日安排。"
    static let noResults = "没有匹配的任务", noResultsHelp = "当前筛选范围内没有符合条件的任务。"
    static let nothing = "今天还没有安排", nothingHelp = "新建今日任务或在时间轴上排期。"
    static let noPending = "今天没有待办", noPendingHelp = "当前范围内没有需要处理的任务。"
    static let noFinished = "今天还没有完成记录", noFinishedHelp = "任务按实际完成时间归入今天。"
    static let removed = "所选项目或标签已失效", removedHint = "保留了原筛选，清除或更换筛选后可查看其他任务。"
    static let missingFolder = "所选文件夹已失效", folderHint = "请在上方更换或清除文件夹范围。"
    static let outside = "所选项目不在当前文件夹内"
    static let issue = "今日任务无法显示", fallback = "已失效"
    static let overdue = "exclamationmark.circle", due = "clock", planned = "calendar", done = "checkmark.circle"
    static let running = "circle.lefthalf.filled", carryover = "arrow.uturn.forward"
    static let today = "今天", range = "–", segments = "查看今天各段排期"
    static func partCount(_ n: Int) -> String { "今天 \(n) 段" }
    static func effort(_ seconds: Int) -> String { "今日投入 \(PlanWorkFormat.duration(seconds))" }
    static let edit = "编辑并同步…", local = "本机详情…", actions = "任务操作", more = "ellipsis.circle"
    static let readOnly = "只读"
    static let documentIcon = "doc.text", openDocument = "打开关联原文"
    static let time = Date.FormatStyle.dateTime.hour().minute().locale(Desktop.dateFormat.locale)
    static let dateTime = Desktop.dateFormat.hour().minute()
    static let day = Desktop.dateFormat.weekday()
    static let full = dateTime.year().second()
    static let dueLabel = "截止", plannedLabel = "计划", completedLabel = "完成"
    static let separator = PlanCalendarLayout.separator
    static let tag = "#", tagsSeparator = "  ", tagsPreview = 2
    static let minRefresh: TimeInterval = 0.25
    static func count(_ label: String, _ n: Int) -> String { "\(label) \(n)" }
    static func more(_ n: Int) -> String { "+\(n)" }
}

enum OmniTodayScope: String, CaseIterable, Identifiable {
    case all = "全部", pending = "待办", completed = "已完成"
    var id: Self { self }

    func count(in page: OmniTodayIndex.Page) -> Int {
        switch self {
        case .all: page.pending + page.completed
        case .pending: page.pending
        case .completed: page.completed
        }
    }

    func includes(_ group: OmniTodayIndex.Group) -> Bool {
        switch self {
        case .all: true
        case .pending: group != .completed
        case .completed: group == .completed
        }
    }
}

extension OmniTodayIndex.Filter {
    var clearingLocalFilters: Self { Self(folderID: folderID, sources: folderID == nil ? .omni : sources) }
    var projectID: String? { if case .project(let id) = project { return id }; return nil }
    var tagID: String? { if case .tag(let id) = tag { return id }; return nil }

    func newTask(at now: Date) -> OmniEditTarget {
        .today(project: projectID, tag: tagID, planned: now)
    }

    func localRequest(version: UUID, at now: Date) -> PlanCreationRequest {
        .init(version: version, day: now, projectID: projectID, tagID: tagID)
    }
}

private extension OmniTodayIndex.Group {
    typealias UI = OmniTodayUI
    var icon: String {
        switch self {
        case .overdue: UI.overdue
        case .dueToday: UI.due
        case .running: UI.running
        case .carryover: UI.carryover
        case .planned: UI.planned
        case .completed: UI.done
        }
    }
    var tint: Color {
        switch self {
        case .overdue: PlanCalendarLayout.amber
        case .dueToday: Ink.accent
        case .running: PlanCalendarLayout.running
        case .carryover: Ink.secondary
        case .planned: Ink.secondary
        case .completed: Ink.completion
        }
    }
}

/// One projection over a complete, already committed archive. UI filtering never
/// narrows the catalog used for completion authorization or triggers a remote read.
struct OmniTodayView: View {
    private typealias Index = OmniTodayIndex
    private typealias UI = OmniTodayUI

    @ObservedObject var store: PlanStore
    @Binding var filter: OmniTodayIndex.Filter
    @Binding var scope: OmniTodayScope
    @Binding var created: UUID?
    let completion: OmniCompletionAccess
    let edit: (PlanItem) -> Void
    let toggle: (PlanItem) -> Void
    let write: (OmniEditTarget) -> Void
    let locate: (UUID) -> Void
    let read: () -> Void
    let open: (PlanItem) -> Void
    let reveal: (PlanItem) -> Void
    @Environment(\.requestAwait) private var requestAwait
    var workspace: Workspace? = nil
    var createdOutside: (() -> Void)? = nil
    var origin: PlanOrigin? = nil
    var showTimeline: (() -> Void)? = nil
    var closeDay: (() -> Void)? = nil
    var continueTask: ((PlanItem) -> Void)? = nil

    private struct Request: Hashable, Sendable {
        let version: UUID
        let filter: Index.Filter
        let clock: UUID
        let enabled: Bool
        let origin: PlanOrigin?

        func canReuse(_ other: Request) -> Bool {
            version == other.version && enabled == other.enabled && origin == other.origin &&
                (filter.folderID == nil) == (other.filter.folderID == nil)
        }
    }
    private enum Snapshot: Sendable {
        case personal(Index.Personal)
        case customer(Index)

        func page(at now: Date, filter: Index.Filter) throws -> Index.Page {
            switch self {
            case .personal(let index): try index.page(now: now, filter: filter)
            case .customer(let index): try index.page(now: now, filter: filter)
            }
        }
    }
    private struct Display {
        let request: Request
        let index: Snapshot
        let page: Index.Page
        let totals: TodayOverviewTotals?
        let agenda: TodayAgendaProjection?
        let date: Date
    }
    @UIState private var clock = UUID()
    @UIState private var display: Display?
    @UIState private var issue: String?
    @UIState private var folded = Set<Index.Group>()
    @UIState private var highlighted: TodayAgenda.Focus?
    @UIState private var collapsed = false
    @Environment(\.inlineTask) private var inline

    private var request: Request {
        Request(version: store.generation, filter: filter, clock: clock,
                enabled: workspace?.omniEnabled ?? false, origin: origin)
    }

    // Keep the index available for reuse by load(), but never flash an
    // older result while applying a new filter or loading another revision.
    private var scopedDisplay: Display? {
        guard let display, display.request.canReuse(request),
              display.request.filter == filter else { return nil }
        return display
    }

    var body: some View {
        let input = request
        return VStack(spacing: .zero) {
            if filter.folderID != nil && (store.catalog == nil || !input.enabled) {
                Spacer()
                BlankState(symbol: UI.icon, title: UI.placeholder, detail: UI.loadHint)
                if input.enabled { Button(PlannerLayout.read, action: read).themedPrimary() }
                Spacer()
            } else {
                toolbar.disabled(inline != nil)
                GeometryReader { geometry in
                    let canSplit = geometry.size.width >= UI.splitMinimum && geometry.size.height >= UI.splitHeight &&
                        filter.folderID == nil &&
                        workspace != nil && showTimeline != nil && inline == nil && issue == nil
                    let split = canSplit && !collapsed && scopedDisplay?.page.unavailable == false
                    VStack(spacing: .zero) {
                        if inline == nil { overview(input, canSplit: canSplit, split: split) }
                        Divider()
                        HStack(spacing: .zero) {
                            taskList(input, compact: split)
                            if split, let projection = scopedDisplay?.agenda, let showTimeline {
                                Divider()
                                TodayAvailabilityBar(store: store, enabled: input.enabled, showTimeline: showTimeline,
                                    filter: filter, origin: origin,
                                    pending: workspace?.omniRefresh.requiresRefresh ?? false, workspace: workspace,
                                    scheduled: { created = $0 }, agenda: projection, listScope: scope, focused: highlighted)
                                    .frame(width: UI.agendaWidth)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Ink.sheet)
        .task(id: input) { await load(input) }
        .task(id: highlighted) {
            guard let id = highlighted else { return }
            do { try await Task.sleep(for: UI.highlightDuration) } catch { return }
            if highlighted == id { highlighted = nil }
        }
        .onChange(of: filter) { _, _ in folded.removeAll() }
        .onChange(of: scope) { _, _ in folded.removeAll() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clock = UUID() }
    }

    private func taskList(_ input: Request, compact: Bool) -> some View {
        VStack(spacing: .zero) {
            if let inline, inline.entry.anchor == nil {
                InlineTaskRow(inline).id(inline.entry.id)
                    .padding(.horizontal, PlannerLayout.margin)
                Divider()
            }
            ScrollViewReader { proxy in
                results(input, compact: compact).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: display?.request == input ? inline?.entry.id : nil) {
                        guard let entry = inline?.entry, let display, display.request == input else { return }
                        if let anchor = entry.anchor, let group = display.page.group(containing: anchor),
                           scope.includes(group) {
                            folded.remove(group)
                        }
                        await Task.yield()
                        guard !Task.isCancelled, request == input, inline?.entry.id == entry.id else { return }
                        proxy.scrollTo(entry.anchor ?? entry.id, anchor: .center)
                    }
                    .task(id: display?.request == input ? created : nil) {
                        guard let id = created, let display, display.request == input else { return }
                        guard let group = display.page.group(containing: id), scope.includes(group) else {
                            created = nil
                            createdOutside?()
                            return
                        }
                        folded.remove(group)
                        await Task.yield()
                        guard !Task.isCancelled, request == input, created == id else { return }
                        proxy.scrollTo(id, anchor: .center)
                        highlighted = .init(row: id)
                        created = nil
                    }
            }
        }
    }

    @ViewBuilder private func overview(_ input: Request, canSplit: Bool, split: Bool) -> some View {
        if filter.folderID != nil {
            if scope != .completed, let workspace, input.enabled, store.catalog != nil {
                DailyFocusPanel(model: workspace, store: store, scope: .today(filter), edit: edit)
            }
        } else if issue == nil {
            if let display = scopedDisplay, !display.page.unavailable {
                if let totals = display.totals, let closeDay {
                    TodayOverview(totals: totals, filtered: hasLocalFilters || origin != nil || scope != .all,
                                  closeDay: closeDay, showsToggle: canSplit, collapsed: $collapsed)
                }
                if display.request == input, scope != .completed, let workspace, let continueTask, display.page.pending > .zero {
                    TodayPriorityPanel(model: workspace, store: store, page: display.page,
                                       date: display.date, enabled: input.enabled,
                                       pending: workspace.omniRefresh.requiresRefresh, resume: continueTask)
                }
            }
            if !split, scope != .completed, let showTimeline {
                TodayAvailabilityBar(store: store, enabled: input.enabled, showTimeline: showTimeline,
                                     filter: filter, origin: origin,
                                     pending: workspace?.omniRefresh.requiresRefresh ?? false, workspace: workspace,
                                     scheduled: { created = $0 })
            }
        }
    }

    private func load(_ input: Request) async {
        issue = nil
        let catalog = input.enabled ? store.catalog : nil
        guard input.filter.folderID == nil || catalog != nil else { display = nil; return }
        let items = store.items, preferences = store.preferences
        let cached = display?.request.canReuse(input) == true ? display?.index : nil
        let job = Task.detached(priority: .userInitiated) {
            let index: Snapshot
            if let cached { index = cached }
            else if input.filter.folderID == nil {
                index = .personal(try Index.Personal(items: items, catalog: catalog, enabled: input.enabled,
                                                     preferences: preferences, origin: input.origin))
            } else if let catalog {
                index = .customer(try Index(catalog: catalog, items: items, workScope: preferences.workScope))
            } else { throw OmniFolderIndex.unavailable }
            let now = Date.now
            let page = try index.page(at: now, filter: input.filter)
            let totals = input.filter.folderID == nil ? TodayOverviewTotals(page: page) : nil
            let agenda = input.filter.folderID == nil && !page.unavailable
                ? try TodayAgendaProjection(page: page, now: now, version: input.version, catalog: catalog,
                                            settings: preferences.effectiveCapacity) : nil
            return (index, page, totals, agenda, now)
        }
        do {
            let (index, page, totals, agenda, now) = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                           onCancel: { job.cancel() })
            guard !Task.isCancelled, input == request else { return }
            if cached == nil || display?.request.filter.sources != input.filter.sources {
                Desktop.log.info("Today snapshot loaded, scoped=\(input.filter.folderID != nil), remote=\(input.enabled), tasks \(page.pending + page.completed, privacy: .public)")
            }
            display = Display(request: input, index: index, page: page, totals: totals, agenda: agenda, date: now)
            // Advance at the next deadline or local midnight, even in manual mode.
            // The task is cancelled when leaving the view or replacing the snapshot.
            try await Task.sleep(for: .seconds(max(UI.minRefresh, page.nextRefresh.timeIntervalSinceNow)))
            if !Task.isCancelled, input == request { clock = UUID() }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == request else { return }
            issue = error.localizedDescription
            Desktop.log.warning("Rejected today snapshot or filter")
        }
    }

    private var hasLocalFilters: Bool { filter != filter.clearingLocalFilters }
    private var resetHelp: String { filter.folderID == nil ? UI.reset : UI.resetScoped }

    private func reset() {
        filter = filter.clearingLocalFilters
        scope = .all
        folded.removeAll()
    }

    private var toolbar: some View {
        let page = scopedDisplay?.page
        return HStack(spacing: MistLayout.interval) {
            Text((display?.date ?? Date.now).formatted(UI.day))
                .font(.headline).lineLimit(UI.line).fixedSize()
            Picker(UI.group, selection: $scope) {
                ForEach(OmniTodayScope.allCases) { option in
                    Text(page.map { UI.count(option.rawValue, option.count(in: $0)) } ?? option.rawValue)
                        .tag(option)
                }
            }
            .navigationSegments().frame(width: UI.tabs)
            Spacer(minLength: .zero)
            HStack(spacing: MistLayout.interval) {
                TodayChoice(project: true, filter: $filter, page: page)
                TodayChoice(project: false, filter: $filter, page: page)
            }.id(filter.folderID).id(store.generation).disabled(page == nil)
            HStack(spacing: MistLayout.gap) {
                Image(systemName: OmniSyncUI.searchIcon).foregroundStyle(Ink.secondary)
                TextField(UI.search, text: $filter.query).textFieldStyle(.plain)
                    .accessibilityLabel(UI.search).help(UI.queryHelp)
                if !filter.query.isEmpty { IconButton(OmniSyncUI.clearIcon, UI.clear) { filter.query = "" } }
            }
            .padding(.horizontal, MistLayout.gap)
            .frame(minWidth: UI.searchMinimum, maxWidth: UI.searchWidth, minHeight: PlannerLayout.stripHeight)
            .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            IconButton(UI.resetIcon, resetHelp, action: reset).disabled(!hasLocalFilters && scope == .all)
        }
        .padding(.horizontal, PlannerLayout.margin).padding(.vertical, MistLayout.interval)
    }

    @ViewBuilder private func results(_ input: Request, compact: Bool) -> some View {
        if let issue {
            VStack {
                BlankState(symbol: OmniSyncUI.warning, title: UI.issue, detail: issue)
                if hasLocalFilters { Button(UI.reset, action: reset).help(resetHelp) }
                else { Button(OmniSyncUI.reload) { store.reload(); clock = UUID() } }
            }
        } else if let display = scopedDisplay {
            let page = display.page
            let target = inline?.entry.anchor ?? created
            let targetGroup = target.flatMap { page.group(containing: $0) }
            Group {
                if page.folderUnavailable {
                    BlankState(symbol: OmniSyncUI.warning, title: UI.missingFolder,
                               detail: page.selection.workScoped ? CustomerUI.outOfScope : UI.folderHint)
                } else if page.unavailable {
                    VStack {
                        let outside = filter.folderID != nil && page.projectUnavailable
                        BlankState(symbol: OmniSyncUI.warning, title: outside ? UI.outside : UI.removed,
                                   detail: page.selection.workScoped ? CustomerUI.outOfScope : UI.removedHint)
                        Button(UI.reset, action: reset).help(resetHelp)
                    }
                } else if scope.count(in: page) == .zero && inline == nil {
                    empty
                } else {
                    let labels = goalLabels(at: display.date)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: .zero, pinnedViews: [.sectionHeaders]) {
                            ForEach(Index.Group.allCases) { group in
                                let entries = page.rows(in: group)
                                if scope.includes(group), !entries.isEmpty {
                                    Section {
                                        if !folded.contains(group) {
                                            PlannerTaskRows(entries, hierarchy: page.hierarchy, item: \.item,
                                                            reveal: group == targetGroup ? target : nil,
                                                            locked: inline != nil) { row in
                                                VStack(alignment: .leading, spacing: .zero) {
                                                    task(row, at: display.date, compact: compact, goal: labels[row.item.reviewIdentity])
                                                        .modifier(TodayDragSource(projection: compact ? display.agenda : nil,
                                                                                  id: row.id))
                                                        .disabled(inline != nil)
                                                    if let inline, inline.entry.anchor == row.id {
                                                        InlineTaskRow(inline)
                                                    }
                                                    Divider()
                                                }
                                            }
                                        }
                                    } header: { heading(group, entries.count).disabled(inline != nil) }
                                }
                            }
                        }
                        // An OmniFocus task keeps its UUID when it moves between
                        // sections. Invalidate the lazy rows and their callbacks
                        // together, leaving the enclosing scroll view in place.
                        .id(display.request)
                        .padding(.horizontal, PlannerLayout.margin)
                    }.id(scope)
                }
            }.disabled(display.request != input)
        } else { ProgressView().controlSize(.small) }
    }

    @ViewBuilder private var empty: some View {
        if hasLocalFilters {
            VStack {
                BlankState(symbol: OmniSyncUI.searchIcon, title: UI.noResults, detail: UI.noResultsHelp)
                Button(UI.reset, action: reset).help(resetHelp)
            }
        } else {
            switch scope {
            case .all: BlankState(symbol: UI.icon, title: UI.nothing, detail: UI.nothingHelp)
            case .pending: BlankState(symbol: UI.done, title: UI.noPending, detail: UI.noPendingHelp)
            case .completed: BlankState(symbol: UI.done, title: UI.noFinished, detail: UI.noFinishedHelp)
            }
        }
    }

    private func heading(_ group: Index.Group, _ count: Int) -> some View {
        let collapsed = folded.contains(group)
        return Button {
            if collapsed { folded.remove(group) } else { folded.insert(group) }
        } label: {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: group.icon).foregroundStyle(group.tint)
                Text(group.label).font(.headline)
                Text(count.formatted()).font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                Spacer()
                Image(systemName: collapsed ? OmniSyncUI.disclosure : OmniSyncUI.expanded)
                    .font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
            }
            .frame(height: UI.groupHeight).background(Ink.sheet).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func goalLabels(at date: Date) -> [UUID: String] {
        guard let workspace, let cycle = workspace.goals.activeCycle,
              let week = try? GoalCycleCalendar.weekIndex(containing: date, in: cycle) else { return [:] }
        return GoalDayLink.index(model: workspace, store: store, cycle: cycle).compactMapValues { links in
            guard let goal = links.first(where: { $0.link.isPrimaryGoal })?.goal else { return nil }
            return "目标：\(goal.title)（第 \(week)/\(cycle.executionWeeks) 周）"
        }
    }

    private func task(_ row: Index.Row, at date: Date, compact: Bool, goal: String?) -> some View {
        let item = row.item
        let mark = PlanCalendarMark(item: item, today: date, completion: completion, running: row.running, phase: row.phase)
        let canEdit = row.canInspect && mark.marker != .past
        let project = row.project?.fullName ?? (item.origin == .omniFocus ? OmniSyncUI.inbox : PlanGroup.project.unassigned)
        let metadata = [compact ? project : nil, context(row, marker: mark.marker, goal: goal)]
            .compactMap { $0 }.joined(separator: UI.separator)
        return HStack(spacing: PlannerLayout.gap) {
            PlanTaskStatusButton(mark: mark, edit: { edit(item) }, toggle: { toggle(item) })
                .disabled(!canEdit)
            Button { edit(item) } label: {
                VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                    Text(verbatim: item.title).lineLimit(UI.titleLines).multilineTextAlignment(.leading)
                        .fontWeight(.medium).foregroundStyle(item.status == .done ? Ink.secondary : Ink.primary)
                    if filter.folderID == nil, canEdit, item.isUnfinished, let hint = ProgressEntryUI.hint(item) {
                        Text(verbatim: hint).font(.callout).foregroundStyle(Ink.accent).lineLimit(UI.line)
                    }
                    if !metadata.isEmpty {
                        Text(verbatim: metadata).font(.caption).foregroundStyle(Ink.secondary)
                            .lineLimit(UI.line).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: UI.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!canEdit)
            .help([item.title, metadata].filter { !$0.isEmpty }.joined(separator: UI.separator))
            let count = item.documentKeys.count
            if !compact && canEdit && count > 1 {
                Button("资料 \(count)", systemImage: "doc.on.doc") { edit(item) }
                    .fixedSize().help("查看全部关联资料")
            } else if !compact && canEdit && count > .zero {
                IconButton(UI.documentIcon, UI.openDocument) { reveal(item) }
            }
            let label = Text(verbatim: project).lineLimit(UI.line).truncationMode(.middle)
                .font(.callout).foregroundStyle(Ink.secondary)
                .frame(width: UI.projectWidth, alignment: .leading).contentShape(Rectangle())
            if !compact && canEdit && row.canOpenOmniFocus {
                Button { locate(item.id) } label: { label }
                    .buttonStyle(.plain).help(OmniSyncUI.locate + UI.separator + project)
            } else if !compact {
                label.help(project)
            }
            if compact, let block = scopedDisplay?.agenda?.destinations[row.id] {
                VStack(alignment: .trailing, spacing: MistLayout.compact) {
                    Button { highlighted = .init(block: block) } label: {
                        Label(block.interval.start.formatted(UI.time), systemImage: UI.planned)
                            .font(.callout.monospacedDigit()).lineLimit(UI.line)
                    }.buttonStyle(.plain).foregroundStyle(Ink.accent).help(UI.locateTime + UI.separator + block.detail)
                    if row.group == .dueToday || row.group == .overdue || row.group == .completed {
                        timestamp(row, at: date, compact: true)
                    }
                }.frame(width: UI.compactStamp, alignment: .trailing)
            } else if let parts = item.scheduleParts?.filter({ $0.displayDay(in: PlanPolicy.calendar) == PlanPolicy.calendar.startOfDay(for: date) }),
               parts.count >= UI.minimumParts {
                TodaySegments(parts: parts, due: row.group == .dueToday || row.group == .overdue ? item.due : nil,
                              dateOnly: PlanDeadline.isDateOnly(item),
                              completed: row.group == .completed ? item.completed : nil)
            } else {
                timestamp(row, at: date, compact: compact)
            }
            HStack(spacing: MistLayout.gap) {
                if canEdit {
                    if filter.folderID == nil, item.isUnfinished, let continueTask {
                        Button(ProgressEntryUI.label(item)) { continueTask(item) }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent).font(.callout).fixedSize()
                            .frame(width: UI.progressWidth)
                            .disabled(item.origin == .omniFocus && workspace?.omniRefresh.requiresRefresh == true)
                    }
                    ZStack { PlanChildButton(item: item) }.frame(width: PlanCalendarLayout.statusSize)
                    Menu { actions(row, mark: mark) } label: { Image(systemName: UI.more) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(UI.actions)
                        .accessibilityLabel(UI.actions)
                }
            }
            .frame(width: filter.folderID == nil ? UI.actionWidth : UI.customerActionWidth, alignment: .trailing)
        }
        .background(highlighted?.taskID == row.id ? Ink.selected : Color.clear,
                    in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .contextMenu { if canEdit { actions(row, mark: mark) } }
    }

    private func context(_ row: Index.Row, marker: OmniCompletionAccess.Marker?, goal: String?) -> String {
        var parts = [String]()
        if !row.canInspect || marker == .past { parts.append(UI.readOnly) }
        if row.schedule?.inherited == true { parts.append(UI.following) }
        if let phase = row.phase, phase != .unscheduled, phase != .done, row.group != .running {
            parts.append(phase.label)
        }
        if row.todaySeconds > .zero { parts.append(UI.effort(row.todaySeconds)) }
        if let goal { parts.append(goal) }
        if filter.folderID == nil || filter.sources == .all { parts.append(row.item.origin.label) }
        if let marker { parts.append(marker.rawValue) }
        let tags = row.item.tags
        if !tags.isEmpty {
            var names = tags.prefix(UI.tagsPreview).map { UI.tag + $0.name }
            if tags.count > names.count { names.append(UI.more(tags.count - names.count)) }
            parts.append(names.joined(separator: UI.tagsSeparator))
        }
        if row.group == .planned || row.group == .running, let due = row.item.due {
            parts.append(UI.dueLabel + UI.separator + (PlanDeadline.isDateOnly(row.item) ?
                due.formatted(Desktop.dateFormat) : due.formatted(UI.dateTime)))
        }
        if row.group == .dueToday || row.group == .overdue, let schedule = row.schedule,
           row.item.scheduleParts == nil {
            parts.append(UI.plannedLabel + UI.separator + schedule.label)
        }
        return parts.joined(separator: UI.separator)
    }

    private func timestamp(_ row: Index.Row, at date: Date, compact: Bool) -> some View {
        let instant: Date?
        let label: String
        switch row.group {
        case .overdue, .dueToday: instant = row.item.due; label = UI.dueLabel
        case .completed: instant = row.item.completed; label = UI.completedLabel
        case .planned, .carryover, .running: instant = row.planned; label = UI.plannedLabel
        }
        let sameDay = instant.map { PlanPolicy.calendar.isDate($0, inSameDayAs: date) } ?? false
        let timedByDue = row.group == .dueToday || row.group == .overdue
        let plan = timedByDue || row.group == .completed ? nil : row.schedule
        let dateOnly = plan != nil && row.plannedTime == nil || (timedByDue && PlanDeadline.isDateOnly(row.item))
        let text = dateOnly ? (sameDay ? UI.today : instant?.formatted(Desktop.dateFormat)) :
            (sameDay ? (plan?.clockLabel ?? instant?.formatted(UI.time)) : instant?.formatted(UI.dateTime))
        let detail = plan?.inherited == true ? plan?.label :
            instant?.formatted(dateOnly ? Desktop.dateFormat : UI.full)
        return Text(verbatim: text ?? PlanCalendarLayout.valueMissing).monospacedDigit().font(.callout)
            .foregroundStyle(row.group.tint).lineLimit(UI.line)
            .frame(width: compact ? UI.compactStamp : UI.timestampWidth, alignment: .trailing)
            .help(label + UI.separator + (detail ?? date.formatted(Desktop.dateFormat)))
    }

    @ViewBuilder private func actions(_ row: Index.Row, mark: PlanCalendarMark) -> some View {
        let item = row.item
        if mark.canToggle { Button(mark.toggleLabel) { toggle(item) } }
        if filter.folderID == nil, item.isUnfinished, let workspace, let date = scopedDisplay?.date {
            if let continueTask {
                Button(ProgressEntryUI.label(item)) { continueTask(item) }
                    .disabled(item.origin == .omniFocus && workspace.omniRefresh.requiresRefresh)
            }
            TodayPriorityCommands(model: workspace, store: store, row: row, date: date,
                                  enabled: request.enabled, pending: workspace.omniRefresh.requiresRefresh)
        }
        Button(UI.local) { edit(item) }
        if mark.marker != .past { PlanInsertionButtons(item: item) }
        if !item.documentKeys.isEmpty { Button(UI.openDocument) { reveal(item) } }
        if row.canOpenOmniFocus {
            if let requestAwait, mark.canToggle, item.status != .done {
                Button(AwaitButton.label) { requestAwait(item) }
            }
            if mark.canToggle { Button(UI.edit) { write(.edit(item)) } }
            Divider()
            Button(OmniSyncUI.locate) { locate(item.id) }
            Button(OmniSyncUI.open) { open(item) }
        }
    }
}

private struct TodaySegments: View {
    private typealias UI = OmniTodayUI
    let parts: [PlanSchedulePart]
    let due: Date?
    let dateOnly: Bool
    let completed: Date?
    @UIState private var presenting = false

    var body: some View {
        Button { presenting = true } label: {
            HStack(spacing: MistLayout.gap) {
                Text(UI.partCount(parts.count))
                Image(systemName: UI.chevron)
            }.font(.callout).frame(width: UI.timestampWidth, alignment: .trailing)
        }
        .buttonStyle(.plain).foregroundStyle(Ink.accent).help(UI.segments)
        .popover(isPresented: $presenting) {
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    if let completed { Text(UI.completedLabel + UI.separator + completed.formatted(UI.time)) }
                    if let due { Text(UI.dueLabel + UI.separator + due.formatted(dateOnly ? Desktop.dateFormat : UI.dateTime)) }
                    ForEach(parts) { part in
                        Text(verbatim: part.clock.label + UI.range + part.endLabel + UI.separator +
                             PlanTimeModel.formatMinutes(part.minutes)).monospacedDigit()
                    }
                }.padding(PlannerLayout.margin)
            }.frame(maxHeight: UI.segmentHeight).fixedSize(horizontal: true, vertical: false)
        }
    }
}

struct TodayChoice: View {
    private typealias UI = OmniTodayUI
    let project: Bool
    @Binding var filter: OmniTodayIndex.Filter
    let page: OmniTodayIndex.Page?
    var width: CGFloat = OmniTodayUI.filterWidth
    @UIState private var presenting = false

    private var selected: Binding<[String]> {
        Binding(get: {
            (project ? filter.projectID : filter.tagID).map { [$0] } ?? []
        }, set: { ids in
            guard ids.count <= TaskFacetSelection.projectLimit else { return }
            if project { filter.project = ids.first.map { .project($0) } ?? .all }
            else { filter.tag = ids.first.map { .tag($0) } ?? .all }
        })
    }

    private var all: String { project ? UI.allProjects : UI.allTags }
    private var special: String { project ? OmniSyncUI.inbox : PlanGroup.tag.unassigned }
    private var onlySpecial: Bool { project ? filter.project == .inbox : filter.tag == .untagged }
    private var label: String {
        if onlySpecial { return special }
        if project, let id = filter.projectID { return page?.projectLabel(id) ?? UI.fallback }
        if !project, let id = filter.tagID { return page?.tagLabel(id) ?? UI.fallback }
        return all
    }

    var body: some View {
        let title = label
        let active = onlySpecial || !selected.wrappedValue.isEmpty
        return Button { presenting = true } label: {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: project ? UI.chooseProject : UI.chooseTag)
                Text(verbatim: title).lineLimit(UI.line).truncationMode(.middle)
                Spacer(minLength: .zero)
                Image(systemName: UI.chevron).font(.caption)
            }
            .foregroundStyle(active ? Ink.accent : Ink.secondary)
            .padding(.horizontal, MistLayout.gap)
            .frame(width: width, height: PlannerLayout.stripHeight)
            .background(active ? Ink.selected : Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(page == nil).help(title)
        .accessibilityLabel(project ? PlanGroup.project.label : PlanGroup.tag.label).accessibilityValue(title)
        .popover(isPresented: $presenting) {
            if let page {
                OmniFacetPopover(options: project ? page.projects : page.tags, selected: selected, single: true,
                                 limit: TaskFacetSelection.projectLimit, close: { presenting = false },
                                 filters: .init(all: all, unassigned: project && !page.selection.allowsInbox ? nil : special,
                                                onlyUnassigned: onlySpecial) {
                                     if project { filter.project = .inbox } else { filter.tag = .untagged }
                                 },
                                 source: filter.folderID != nil ? .directory : (project ? .todayProjects : .todayTags))
            }
        }
    }
}

private struct TodayDragSource: ViewModifier {
    let projection: TodayAgendaProjection?
    let id: UUID

    func body(content: Content) -> some View {
        if let projection, projection.draggable.contains(id) {
            content.draggable(PlanDragPayload(sessionID: projection.session, storeGeneration: projection.version,
                                              taskID: id, fromBacklog: true))
                .help(OmniTodayUI.dragHelp)
        } else { content }
    }
}
