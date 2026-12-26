import AppKit
import SwiftUI
import IsleCore
import OSLog

enum OmniTodayUI {
    static let shortTitle = "今日任务", title = "OmniFocus 今日任务"
    static let icon = "calendar.day.timeline.left", add = "plus", newTask = "新建今日任务"
    static let newOther = "新建 OmniFocus 任务…", highlightDuration = Duration.seconds(3)
    static let hint = "汇总范围内的逾期、今日截止、今日计划和今日完成任务。同一任务只列一次。"
    static let createHint = "预填今天的计划时间和已选项目、标签。在允许使用收件箱时，未选项目的任务放入收件箱。"
    static let footer = "包含收件箱 · 截止优先 · 按任务去重"
    static let group = "任务范围", allProjects = "全部项目", allTags = "全部标签"
    static let chooseProject = "folder", chooseTag = "tag", chevron = "chevron.down"
    static let search = "搜索任务、项目或标签", queryHelp = "输入任务名、父任务名、项目或标签路径"
    static let clear = "清除搜索", reset = "清除筛选", resetIcon = "arrow.counterclockwise"
    static let resetScoped = "清除项目、标签、搜索和状态筛选，保留当前文件夹"
    static let filterWidth: CGFloat = 112, tabs: CGFloat = 218, searchWidth: CGFloat = 244
    static let searchMinimum: CGFloat = 142, projectWidth: CGFloat = 206
    static let timestampWidth: CGFloat = 123
    static let rowHeight: CGFloat = 55, groupHeight: CGFloat = 36, titleLines = 2, line = 1
    static let placeholder = "尚未读取 OmniFocus", loadHint = "读取项目、标签和任务后，可在这里查看今日安排。"
    static let noResults = "没有匹配的任务", noResultsHelp = "当前筛选范围内没有符合条件的任务。"
    static let nothing = "今天还没有安排", nothingHelp = "今日计划、今日截止、已逾期和今天完成的任务会显示在这里。"
    static let noPending = "今天没有待办", noPendingHelp = "没有逾期、今日截止或今天计划的未完成任务。"
    static let noFinished = "今天还没有完成记录", noFinishedHelp = "任务按实际完成时间归入今天。"
    static let removed = "所选项目或标签已失效", removedHint = "保留了原筛选，清除或更换筛选后可查看其他任务。"
    static let missingFolder = "所选文件夹已失效", folderHint = "请在上方更换或清除文件夹范围。"
    static let outside = "所选项目不在当前文件夹内"
    static let issue = "今日任务无法显示", fallback = "已失效"
    static let overdue = "exclamationmark.circle", due = "clock", planned = "calendar", done = "checkmark.circle"
    static let edit = "编辑并同步…", local = "本机详情…", actions = "任务操作", more = "ellipsis.circle"
    static let documentIcon = "doc.text", openDocument = "打开关联原文"
    static let time = Date.FormatStyle.dateTime.hour().minute().locale(Desktop.dateFormat.locale)
    static let dateTime = Desktop.dateFormat.hour().minute()
    static let day = Desktop.dateFormat.weekday()
    static let full = dateTime.year().second()
    static let dueLabel = "截止", plannedLabel = "计划", completedLabel = "完成"
    static let separator = PlanCalendarLayout.separator
    static let parent = "上级 ", tag = "#", tagsSeparator = "  ", tagsPreview = 2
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
}

private extension OmniTodayIndex.Group {
    typealias UI = OmniTodayUI
    var icon: String {
        switch self {
        case .overdue: UI.overdue
        case .dueToday: UI.due
        case .planned: UI.planned
        case .completed: UI.done
        }
    }
    var tint: Color {
        switch self {
        case .overdue: PlanCalendarLayout.amber
        case .dueToday: Ink.accent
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

    private struct Request: Hashable, Sendable {
        let version: UUID
        let filter: Index.Filter
        let clock: UUID
    }
    private struct Display {
        let request: Request
        let index: Index
        let page: Index.Page
        let date: Date
    }
    @UIState private var clock = UUID()
    @UIState private var display: Display?
    @UIState private var issue: String?
    @UIState private var folded = Set<Index.Group>()
    @UIState private var highlighted: UUID?
    @Environment(\.inlineTask) private var inline

    private var request: Request { Request(version: store.generation, filter: filter, clock: clock) }

    // Keep the index available for reuse by load(), but never flash an
    // older result while applying a new filter or loading another revision.
    private var scopedDisplay: Display? {
        guard let display, display.request.version == store.generation,
              display.request.filter == filter else { return nil }
        return display
    }

    var body: some View {
        let input = request
        return VStack(spacing: .zero) {
            if store.catalog == nil {
                Spacer()
                BlankState(symbol: UI.icon, title: UI.placeholder, detail: UI.loadHint)
                Button(PlannerLayout.read, action: read).themedPrimary()
                Spacer()
            } else {
                toolbar.disabled(inline != nil)
                if let workspace, scope != .completed, inline == nil {
                    DailyFocusPanel(model: workspace, store: store, scope: .today(filter), edit: edit)
                }
                Divider()
                ScrollViewReader { proxy in
                    results(input).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .task(id: display?.request == input ? inline?.entry.id : nil) {
                            guard let entry = inline?.entry else { return }
                            await Task.yield()
                            if !Task.isCancelled { proxy.scrollTo(entry.anchor ?? entry.id, anchor: .center) }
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
                            highlighted = id
                            created = nil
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

    private func load(_ input: Request) async {
        issue = nil
        guard let catalog = store.catalog else { display = nil; return }
        let items = store.items, workScope = store.preferences.workScope
        let cached = display?.request.version == input.version ? display?.index : nil
        let job = Task.detached(priority: .userInitiated) {
            let index = try cached ?? Index(catalog: catalog, items: items, workScope: workScope)
            let now = Date.now
            return try (index, index.page(now: now, filter: input.filter), now)
        }
        do {
            let (index, page, now) = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                           onCancel: { job.cancel() })
            guard !Task.isCancelled, input == request else { return }
            if cached == nil || display?.request.filter.sources != input.filter.sources {
                Desktop.log.info("Today snapshot loaded, sources \(input.filter.sources.rawValue, privacy: .public), tasks \(page.pending + page.completed, privacy: .public)")
            }
            display = Display(request: input, index: index, page: page, date: now)
            // Advance at the next deadline or local midnight, even in manual mode.
            // The task is cancelled when leaving the view or replacing the snapshot.
            try await Task.sleep(for: .seconds(max(UI.minRefresh, page.nextRefresh.timeIntervalSinceNow)))
            if !Task.isCancelled, input == request { clock = UUID() }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == request else { return }
            issue = error.localizedDescription
            Desktop.log.warning("Rejected OmniFocus today snapshot or filter")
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

    @ViewBuilder private func results(_ input: Request) -> some View {
        if let issue {
            VStack {
                BlankState(symbol: OmniSyncUI.warning, title: UI.issue, detail: issue)
                if hasLocalFilters { Button(UI.reset, action: reset).help(resetHelp) }
                else { Button(PlannerLayout.refresh, action: read) }
            }
        } else if let display = scopedDisplay {
            let page = display.page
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
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: .zero, pinnedViews: [.sectionHeaders]) {
                            ForEach(Index.Group.allCases) { group in
                                let entries = page.rows(in: group)
                                if scope.includes(group), !entries.isEmpty {
                                    Section {
                                        if !folded.contains(group) {
                                            ForEach(entries) { row in
                                                VStack(alignment: .leading, spacing: .zero) {
                                                    task(row, at: display.date).disabled(inline != nil)
                                                    if let inline, inline.entry.anchor == row.id {
                                                        InlineTaskRow(inline)
                                                    }
                                                    Divider()
                                                }.id(row.id)
                                            }
                                        }
                                    } header: { heading(group, entries.count).disabled(inline != nil) }
                                }
                            }
                            if let inline, inline.entry.anchor == nil {
                                InlineTaskRow(inline).id(inline.entry.id)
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

    private func task(_ row: Index.Row, at date: Date) -> some View {
        let item = row.item
        let mark = PlanCalendarMark(item: item, today: date, completion: completion)
        let project = row.project?.fullName ?? OmniSyncUI.inbox
        let metadata = context(row, marker: mark.marker)
        return HStack(spacing: PlannerLayout.gap) {
            PlanTaskStatusButton(mark: mark, edit: { edit(item) }, toggle: { toggle(item) })
            Button { edit(item) } label: {
                VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                    Text(verbatim: item.title).lineLimit(UI.titleLines).multilineTextAlignment(.leading)
                        .fontWeight(.medium).foregroundStyle(item.status == .done ? Ink.secondary : Ink.primary)
                    if !metadata.isEmpty {
                        Text(verbatim: metadata).font(.caption).foregroundStyle(Ink.secondary)
                            .lineLimit(UI.line).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: UI.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help([item.title, metadata].filter { !$0.isEmpty }.joined(separator: UI.separator))
            let count = item.documentKeys.count
            if count > 1 {
                Button("资料 \(count)", systemImage: "doc.on.doc") { edit(item) }
                    .fixedSize().help("查看全部关联资料")
            } else if count > .zero {
                IconButton(UI.documentIcon, UI.openDocument) { reveal(item) }
            }
            let label = Text(verbatim: project).lineLimit(UI.line).truncationMode(.middle)
                .font(.callout).foregroundStyle(Ink.secondary)
                .frame(width: UI.projectWidth, alignment: .leading).contentShape(Rectangle())
            if row.canOpenOmniFocus {
                Button { locate(item.id) } label: { label }
                    .buttonStyle(.plain).help(OmniSyncUI.locate + UI.separator + project)
            } else {
                label.help(project)
            }
            timestamp(row, at: date)
            if mark.marker != .past { PlanChildButton(item: item) }
            Menu { actions(row, mark: mark) } label: { Image(systemName: UI.more) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(UI.actions)
                .accessibilityLabel(UI.actions)
        }
        .background(highlighted == row.id ? Ink.selected : Color.clear,
                    in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .contextMenu { actions(row, mark: mark) }
    }

    private func context(_ row: Index.Row, marker: OmniCompletionAccess.Marker?) -> String {
        var parts = [String]()
        if filter.sources == .all { parts.append(row.item.origin.label) }
        if let marker { parts.append(marker.rawValue) }
        if let parent = row.parentTitle { parts.append(UI.parent + parent) }
        let tags = row.item.tags
        if !tags.isEmpty {
            var names = tags.prefix(UI.tagsPreview).map { UI.tag + $0.name }
            if tags.count > names.count { names.append(UI.more(tags.count - names.count)) }
            parts.append(names.joined(separator: UI.tagsSeparator))
        }
        if row.group == .planned, let due = row.item.due {
            parts.append(UI.dueLabel + UI.separator + due.formatted(UI.dateTime))
        }
        if row.group == .dueToday || row.group == .overdue, let schedule = row.schedule, schedule.inherited {
            parts.append(UI.plannedLabel + UI.separator + schedule.label)
        }
        return parts.joined(separator: UI.separator)
    }

    private func timestamp(_ row: Index.Row, at date: Date) -> some View {
        let instant: Date?
        let label: String
        switch row.group {
        case .overdue, .dueToday: instant = row.item.due; label = UI.dueLabel
        case .completed: instant = row.item.completed; label = UI.completedLabel
        case .planned: instant = row.plannedTime; label = UI.plannedLabel
        }
        let sameDay = instant.map { PlanPolicy.calendar.isDate($0, inSameDayAs: date) } ?? false
        let plan = row.group == .planned ? row.schedule : nil
        let text = plan?.clockLabel ?? instant?.formatted(sameDay ? UI.time : UI.dateTime) ?? PlanCalendarLayout.valueMissing
        let detail = plan?.inherited == true ? plan?.label : instant?.formatted(UI.full)
        return Text(verbatim: text).monospacedDigit().font(.callout)
            .foregroundStyle(row.group.tint).lineLimit(UI.line)
            .frame(width: UI.timestampWidth, alignment: .trailing)
            .help(label + UI.separator + (detail ?? date.formatted(Desktop.dateFormat)))
    }

    @ViewBuilder private func actions(_ row: Index.Row, mark: PlanCalendarMark) -> some View {
        let item = row.item
        if mark.canToggle { Button(mark.toggleLabel) { toggle(item) } }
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
                                 })
            }
        }
    }
}
