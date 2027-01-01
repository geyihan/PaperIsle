import AppKit
import SwiftUI
import IsleCore
import OSLog

enum GanttUI {
    static let materialWidth: CGFloat = 48
    static let title = "甘特图", icon = "chart.bar.xaxis"
    static let hint = "拖动单日块或区间左端改期 · 右键选择日期 · 截止时间不变"
    static let progressHint = "项目进度按筛选范围内的非临时末级任务计算，含未排期，不受折叠和时段影响。"
    static let empty = "当前时段没有匹配任务", emptyHint = "切换时段、项目或文件夹查看其他任务。"
    static let failure = "无法显示甘特图", retry = "重新载入"
    static let previous = "上一时段", next = "下一时段", today = "今天", scale = "刻度"
    static let projects = "筛选项目", allProjects = "全部项目", clearProjects = "清除项目选择"
    static let clearGroup = "清除日历分组筛选", column = "项目与任务", progress = "进度"
    static let window = "排期", plan = "计划", due = "截止", done = "实际完成", follows = "随上级"
    static let projectColorsKey = "PaperIsle.gantt.colorByProject", colorChoice = "按项目配色"
    static let colorHelp = "同一项目的任务和子任务始终使用同色。取消后统一使用界面主题色。"
    static let windowHelp = "从计划日到预计结束日，截止日单独标记。"
    static let dueOnly = "仅截止", ellipsis = "…"
    static let overdue = "已逾期", conflict = "日期冲突", unscheduled = "未排期", weekend = "周末"
    static let conflictHelp = "截止日早于计划日，请核对日期。"
    static let separator = " · ", range = " – ", dateFormat = "%d/%d"
    static let reset = "xmark.circle.fill", open = "展开", close = "收起", controls = "时间刻度"
    static let task = "任务详情", closed = "chevron.right", expanded = "chevron.down"
    static let noDate = "没有计划或截止日期", cell = NSUserInterfaceItemIdentifier("PaperIsle.Gantt.row")
    static let row: CGFloat = 46, dateHeight: CGFloat = 46, bar: CGFloat = 26, projectBar: CGFloat = 6
    static let labelMin: CGFloat = 250, labelMax: CGFloat = 364, labelRatio = 0.305
    static let marker: CGFloat = 11, finishMarker: CGFloat = 14, labelIndent: CGFloat = 12
    static let maxIndents = 5, tick: CGFloat = 1, pointGap: CGFloat = 14, radius: CGFloat = 6
    static let restOpacity = 0.65, todayOpacity = 0.055, gridOpacity = 0.48, lineOpacity = 0.70
    static let labelGap: CGFloat = 8, blockInset: CGFloat = 3, minimumLabel: CGFloat = 36
    static let blockLabel = Font.system(size: 12, weight: .medium)
    static let todayBadge: CGFloat = 21, capHeight: CGFloat = 5, legendWidth: CGFloat = 22
    static let progressHeight: CGFloat = 4, preferredLabel: CGFloat = 144
    static let trackOpacity = 0.14, hoverOpacity = 0.055, captionOpacity = 0.91
    static let captionHeight: CGFloat = 18
    static let parentIcon = "folder.fill", daySymbol = "calendar", followsIcon = "arrow.turn.down.right"
    static let markerPad: CGFloat = 8, mid: CGFloat = 0.5, segmentWidth: CGFloat = 42
    static let rollupWidth: CGFloat = 58, strip: CGFloat = 48, legend: CGFloat = 36
    static let back = "chevron.left", alert = "exclamationmark.circle", folder = "folder"
    static let completionSymbol = "checkmark.circle.fill", dueSymbol = "diamond.fill"
    static let planSymbol = "circle.fill"
    static let dayLine: CGFloat = 1.5
    static let textGap: CGFloat = 2, iconWidth: CGFloat = 22, headerInset: CGFloat = 14
    static let markerLane: CGFloat = 12, innerInset: CGFloat = 6
    static let create = "新建", createIcon = "plus", createInProject = "新建任务到"
    static let highlightWidth: CGFloat = 3

    static func shortDate(_ date: Date) -> String {
        let cal = PlanPolicy.calendar
        return String(format: dateFormat, cal.component(.month, from: date), cal.component(.day, from: date))
    }

    static func count(_ value: Int) -> String { "已选 \(value) 个项目" }
    static func group(_ group: PlanGroup, count: Int) -> String { "\(group.label) \(count)" }
    static func fraction(_ finished: Int, _ total: Int) -> String {
        guard total > .zero else { return PlanCalendarLayout.valueMissing }
        return "\(finished)/\(total)"
    }
    static func labelWidth(_ width: CGFloat) -> CGFloat { min(labelMax, max(labelMin, width * labelRatio)) }
}

struct GanttSelection: Equatable, Sendable {
    var projects = Set<String>()
    var folded = Set<String>()
    var collapsed = Set<UUID>()
}

enum GanttLine: Sendable {
    case project(GanttProjection.Project, folded: Bool)
    case task(GanttProjection.Row, folded: Bool)
}

/// Exclude hidden projects before building the chooser and the table.
/// Narrowing the temporary selection must never widen the visible scope.
struct GanttListing: Sendable {
    let id = UUID()
    let period: GanttPeriod
    let lines: [GanttLine]
    let visibleTaskIDs: Set<UUID>
    let buckets: [PlanBucket]
    let hiddenIDs: Set<String>
    let creationProjects: Set<String>?
    // The sheet receives only the in-scope IDs. Resetting its manual list
    // must not forget preferences for projects outside this work scope.
    let visibility: GanttVisibility
    let reservedHidden: Set<String>
    private let work: PlanWorkScope.Resolution

    enum Location: Equatable, Sendable {
        case visible(Int)
        case expand(GanttSelection)
        case outside
    }

    init(period: GanttPeriod, projection: GanttProjection, selection: GanttSelection,
         visibility: GanttVisibility = .init()) throws {
        var rows = [GanttLine](), choices = [PlanBucket]()
        var hidden = Set<String>()
        for project in projection.projects {
            try Task.checkCancellation()
            if visibility.hides(project) {
                hidden.insert(project.id)
                continue
            }
            choices.append(PlanBucket(id: project.id, label: project.title, path: project.title,
                                      count: project.rows.count))
            guard selection.projects.isEmpty || selection.projects.contains(project.id) else { continue }
            let folded = selection.folded.contains(project.id)
            rows.append(.project(project, folded: folded))
            if folded { continue }
            var cutoff = Int.max
            for row in project.rows {
                try Task.checkCancellation()
                guard row.depth <= cutoff else { continue }
                let folded = row.hasChildren && selection.collapsed.contains(row.id)
                cutoff = folded ? row.depth : .max
                rows.append(.task(row, folded: folded))
            }
        }
        self.period = period
        let work = projection.workScope
        self.work = work
        let reserved = visibility.hidden.filter { !work.allowsProject($0) }
        reservedHidden = reserved
        self.visibility = GanttVisibility(hidden: visibility.hidden.subtracting(reserved),
                                          hideCompleted: visibility.hideCompleted)
        hiddenIDs = hidden
        let targets = selection.projects.subtracting(visibility.hidden).subtracting(hidden).filter { id in
            let unassigned = id == GanttProjection.unassignedKey(for: .omniFocus)
                || id == GanttProjection.unassignedKey(for: .local)
            return work.allowsProject(unassigned ? nil : id)
        }
        creationProjects = !selection.projects.isEmpty && targets.isEmpty ? nil : targets
        lines = rows
        visibleTaskIDs = Set(rows.compactMap { line -> UUID? in
            guard case .task(let row, _) = line else { return nil }
            return row.id
        })
        buckets = choices
    }

    func merging(_ draft: GanttVisibility) throws -> GanttVisibility {
        guard draft.hidden.allSatisfy({ work.allowsProject($0) }) else { throw GanttVisibility.stale }
        guard draft.hidden.count + reservedHidden.count <= PlanPolicy.maxPreferences else { throw GanttVisibility.full }
        return GanttVisibility(hidden: draft.hidden.union(reservedHidden), hideCompleted: draft.hideCompleted)
    }

    /// Reveal only ancestors of the saved task. A different project, customer,
    /// source or time window must never be opened merely to find a new row.
    func locate(_ id: UUID, in projection: GanttProjection, selection: GanttSelection) throws -> Location {
        for (index, line) in lines.enumerated() {
            try Task.checkCancellation()
            if case let .task(row, _) = line, row.id == id { return .visible(index) }
        }
        guard !selection.folded.isEmpty || !selection.collapsed.isEmpty else { return .outside }
        for project in projection.projects where selection.projects.isEmpty || selection.projects.contains(project.id) {
            try Task.checkCancellation()
            guard !hiddenIDs.contains(project.id) else { continue }
            guard let index = project.rows.firstIndex(where: { $0.id == id }) else { continue }
            var next = selection
            next.folded.remove(project.id)
            var depth = project.rows[index].depth
            for parent in project.rows[..<index].reversed() {
                guard depth > .zero else { break }
                if parent.depth < depth {
                    next.collapsed.remove(parent.id)
                    depth = parent.depth
                }
            }
            return next == selection ? .outside : .expand(next)
        }
        return .outside
    }
}

/// Only carry a scroll offset across a confirmed reschedule. Never reuse a
/// previous customer's rows while the new projection is being prepared.
@MainActor final class GanttScrollAnchor {
    weak var scroll: NSScrollView?
    var restore: CGFloat?
    var restoringTask: UUID?

    func clear() {
        restore = nil
        restoringTask = nil
    }
}

struct GanttView: View {
    private typealias UI = GanttUI
    private struct Request: Equatable, Sendable {
        let version: UUID
        let filter: PlanFilter
        let omni: Bool
        let selection: GanttSelection
        let visibility: String
        let zoom: GanttZoom
        let clock: Date
        let zone: TimeZone
        let baseline: GanttBaselineMode
        let captureID: UUID?
        let sequential: Bool
        let critical: Bool
        let calendarEnabled: Bool
        let calendarReadable: Bool
        let calendarSettings: CalendarBusyFeed.Settings?
    }
    private struct Snapshot: Sendable {
        let period: GanttPeriod
        let projection: GanttProjection
        let calendar: CalendarBusyFeed.Result
        let refresh: Date
    }
    private struct Display: Identifiable, Sendable {
        var id: UUID { listing.id }
        let request: Request
        let snapshot: Snapshot
        let listing: GanttListing
        let metrics: GanttMetrics
    }
    private struct Reveal: Equatable {
        let task: UUID?
        let listing: UUID?
    }
    private struct Highlight: Equatable {
        let listing: UUID
        let row: Int
    }
    @ObservedObject var store: PlanStore
    var ganttWorkspace: Workspace? = nil
    @Binding var filter: PlanFilter
    @Binding var zoom: GanttZoom
    @Binding var selection: GanttSelection
    let omniEnabled: Bool
    let protectedRoots: () -> [URL]
    let edit: (PlanItem) -> Void
    let workAction: (GanttWorkAction, String, GanttListing, UUID) -> Void
    var create: ((Date?, Set<String>) -> Void)? = nil
    var createdID: UUID? = nil
    var creationVisibility: ((UUID, Bool) -> Void)? = nil
    var anchor: GanttScrollAnchor? = nil
    var move: ((PlanItem, Date, UUID, String) -> Void)? = nil
    var moveFourWay: ((PlanItem, GanttFourWayTarget, UUID, String) -> Void)? = nil
    var regroup: ((PlanItem, String, UUID) -> Void)? = nil
    var revealDocument: ((PlanItem) -> Void)? = nil
    var sheetChanged: (Bool) -> Void = { _ in }
    @AppStorage(GanttUI.projectColorsKey) private var colorByProject = false
    @AppStorage(GanttVisibility.storageKey) private var visibility = ""
    @AppStorage(PlanCreationUI.showOriginsKey) private var showOrigins = false
    @AppStorage("PaperIsle.gantt.showDependencies") private var showDependencies = true
    @AppStorage("PaperIsle.gantt.showSequential") private var showSequential = true
    @AppStorage("PaperIsle.gantt.showWorkload") private var showWorkload = true
    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var baselineMode: GanttBaselineMode = .off
    @UIState private var currentBaseline: GanttBaselineCapture?
    @UIState private var workloadMode: PlanCapacitySettings.Mode = .hours
    @UIState private var workloadSelectedDay: Date?
    @UIState private var dependencyTarget: PlanItem?
    @UIState private var slotPage: Display?
    @UIState private var showPaths = false
    @UIState private var exportSnapshot: GanttExportDocument?
    @UIState private var highlight: Highlight?
    @UIState private var picking = false
    @UIState private var managing: Display?
    @UIState private var lastChange: GanttVisibility.Change?
    @UIState private var changeIssue: String?
    @UIState private var clock = Date.now
    @UIState private var display: Display?
    @UIState private var issue: String?

    private var editingSchedule: Bool {
        slotPage != nil || dependencyTarget != nil || managing != nil
    }

    private var request: Request {
        Request(version: store.generation, filter: filter, omni: omniEnabled, selection: selection,
                visibility: visibility, zoom: zoom, clock: clock, zone: .current,
                baseline: baselineMode, captureID: currentBaseline?.id, sequential: showSequential, critical: showPaths,
                calendarEnabled: includeCalendar, calendarReadable: includeCalendar && CalendarBusyFeed.readable,
                calendarSettings: includeCalendar ? CalendarBusyFeed.settings() : nil)
    }

    var body: some View {
        let input = request
        let page = display?.request == input ? display?.listing : nil
        VStack(spacing: .zero) {
            toolbar(page)
            if let model = ganttWorkspace {
                GoalGanttMilestoneStrip(model: model) { weekStart in
                    filter.focus = weekStart
                }
            }
            if display?.request == input, let warning = display?.snapshot.calendar.status.warning {
                Label(warning, systemImage: CalendarBusyFeed.warningIcon)
                    .font(.caption).foregroundStyle(PlanCalendarLayout.amber)
            }
            Divider()
            Group {
                if let issue {
                    VStack(spacing: PlannerLayout.gap) {
                        BlankState(symbol: UI.alert, title: UI.failure, detail: issue)
                        if (try? GanttVisibility.decode(visibility)) == nil {
                            Button(GanttVisibilityUI.reset) { visibility = "" }
                        } else {
                            Button(UI.retry) { clock = .now }
                        }
                    }
                } else if let display, Self.sameScope(display.request, input), !display.listing.lines.isEmpty {
                    let listing = display.listing
                    let baselines = display.metrics.baselines
                    let depGraph = display.metrics.graph
                    let dayLoads = display.metrics.loads
                    let highlightedByWorkload: Set<UUID> = workloadSelectedDay.flatMap { day in
                        dayLoads.first(where: { PlanPolicy.calendar.isDate($0.date, inSameDayAs: day) })?.coveringTaskIDs
                    } ?? []
                    VStack(spacing: .zero) {
                        if showPaths && page != nil {
                            if let paths = display.metrics.paths {
                                HStack {
                                    Text("关键任务 \(paths.criticalCount) 项 · 资料不足 \(paths.incompleteCount) 项")
                                    Spacer()
                                    Text("悬停或使用旁白查看最早和最晚排期").lineLimit(1)
                                }.font(.caption).foregroundStyle(Ink.secondary).padding(.horizontal, MistLayout.interval)
                            } else {
                                Text(GanttLagPolicy.unavailable.message).font(.caption).foregroundStyle(.red)
                            }
                        }
                        GanttHeader(period: listing.period)
                        Divider()
                        GanttTable(listing: listing, colorByProject: colorByProject,
                                   showOrigins: showOrigins || filter.customer?.sources == .all,
                                   highlightedRow: highlight?.listing == listing.id ? highlight?.row : nil,
                                   workloadHighlightedIDs: highlightedByWorkload,
                                   baselines: baselines,
                                   pathMarks: showPaths && page != nil ? display.metrics.paths?.marks ?? [:] : [:],
                                   dependencyGraph: depGraph,
                                   showDependencies: showDependencies,
                                   showSequential: showSequential,
                                   createProject: create == nil ? nil : { project in
                                       startCreation(in: listing, projects: [project])
                                   },
                                   anchor: anchor,
                                   move: move == nil ? nil : { item, day in
                                       guard self.display?.listing.id == listing.id,
                                             request == display.request, store.generation == input.version else { return }
                                       let key = GanttProjection.projectKey(for: item)
                                       guard let project = listing.buckets.first(where: { $0.id == key }) else { return }
                                       move?(item, day, input.version, project.label)
                                   },
                                   moveFourWay: moveFourWay == nil ? nil : { item, target in
                                       guard self.display?.listing.id == listing.id,
                                             request == display.request, store.generation == input.version else { return }
                                       let key = GanttProjection.projectKey(for: item)
                                       guard let project = listing.buckets.first(where: { $0.id == key }) else { return }
                                       moveFourWay?(item, target, input.version, project.label)
                                   },
                                   revealDocument: revealDocument,
                                   regroup: { item, key in
                                       guard self.display?.listing.id == listing.id,
                                             request == display.request, store.generation == input.version else { return }
                                       regroup?(item, key, input.version)
                                   },
                                   manageDependencies: { task in
                                       guard self.display?.listing.id == listing.id, request == display.request,
                                             listing.visibleTaskIDs.contains(task.id) else { return }
                                       dependencyTarget = task
                                   },
                                   hideProject: { hide($0, in: listing) },
                                   workAction: { action, id in
                                       guard self.display?.listing.id == listing.id, request == display.request else {
                                           PlanArchivePolicy.log.warning("Rejected outdated Gantt project menu")
                                           return
                                       }
                                       workAction(action, id, listing, input.version)
                                   },
                                   toggleProject: foldProject, toggleParent: foldTask) { item in
                            guard request == display.request, store.generation == input.version else { return }
                            edit(item)
                        }
                        if showWorkload {
                            Divider()
                            GanttWorkloadStrip(
                                listing: listing, loads: dayLoads, mode: $workloadMode,
                                selectedDay: $workloadSelectedDay,
                                settings: store.preferences.effectiveCapacity
                            )
                        }
                    }
                    .disabled(page == nil)
                } else if let page, !page.hiddenIDs.isEmpty {
                    VStack(spacing: PlannerLayout.gap) {
                        BlankState(symbol: GanttVisibilityUI.hiddenIcon, title: UI.empty,
                                   detail: GanttVisibilityUI.empty(page.hiddenIDs.count))
                        Button(GanttVisibilityUI.title) { managing = display }
                    }
                } else if page != nil {
                    BlankState(symbol: UI.icon, title: UI.empty, detail: UI.emptyHint)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            GanttLegend(colorByProject: $colorByProject,
                        showDependencies: $showDependencies,
                        showSequential: $showSequential,
                        showWorkload: $showWorkload,
                        zoom: zoom, undoVisibility: undoAction)
        }
        .onReceive(CalendarBusyFeed.changes) { _ in if CalendarBusyFeed.enabled { clock = .now } }
        .onAppear { workloadMode = store.preferences.effectiveCapacity.mode }
        .sheet(item: $slotPage) { opened in
            if opened.request == request, opened.id == display?.id {
                let source = opened.request
                GanttSlotSheet(store: store, input: .init(version: source.version, filter: source.filter,
                    enabled: source.omni, visibility: source.visibility), projects: source.selection.projects,
                    range: opened.snapshot.period.interval, feed: opened.snapshot.calendar,
                    enabled: source.calendarEnabled, readable: source.calendarReadable, zone: source.zone,
                    isCurrent: { request == source && display?.id == opened.id })
                    .paperTint()
            } else {
                Button(GanttSlotSheet.stale) { slotPage = nil }.keyboardShortcut(.cancelAction)
                    .padding(PlannerLayout.margin)
            }
        }
        .sheet(item: $dependencyTarget) { target in
            GanttDependencySheet(store: store, task: target, filter: filter,
                                 omniEnabled: omniEnabled, visibility: visibility).paperTint()
        }
        .sheet(isPresented: Binding(
            get: { exportSnapshot != nil },
            set: { if !$0 { exportSnapshot = nil } }
        )) {
            if let doc = exportSnapshot {
                GanttExportSheet(
                    document: doc, protectedRoots: protectedRoots,
                    initialOptions: GanttExportOptions(
                        colorByProject: colorByProject,
                        showDependencies: showDependencies,
                        showSequential: showSequential,
                        showBaseline: baselineMode != .off,
                        showWorkload: showWorkload
                    )
                ).paperTint()
            }
        }
        .task(id: input) { await load(input) }
        .task(id: page?.id) {
            guard let page, let snapshot = display?.metrics.lagSnapshot, input.critical else { return }
            let archive = GanttLagArchive(home: store.reportHome)
            do {
                try await LocalArchiveFile<GanttLagPolicy>.monitor(home: store.reportHome,
                    allowMissing: !snapshot.hasFile) { try archive.check(snapshot) }
            } catch {
                guard !Task.isCancelled, page.id == display?.id, request == input else { return }
                do {
                    try archive.check(snapshot)
                    showPaths = false
                    issue = GanttLagPolicy.unavailable.message
                } catch { clock = .now }
            }
        }
        .task(id: Reveal(task: createdID, listing: page?.id)) {
            // The task identity already includes the listing. The same item
            // can be saved twice before the first highlight has faded.
            if let createdID, let page { await reveal(createdID, in: page) }
        }
        .task(id: highlight) {
            guard let highlight else { return }
            do { try await Task.sleep(for: PlanCreationUI.highlightDuration) } catch { return }
            if self.highlight == highlight { self.highlight = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name.NSSystemTimeZoneDidChange)) { _ in
            clock = .now
        }
        .onChange(of: filter.customer) { old, new in
            guard old?.folderID != new?.folderID || old?.projectID != new?.projectID ||
                  old?.tagID != new?.tagID else { return }
            selection = GanttSelection()
        }
        .onChange(of: filter.source) { _, _ in
            if filter.customer == nil { selection = GanttSelection() }
        }
        .onChange(of: store.generation) { _, _ in
            picking = false
            lastChange = nil
        }
        .onChange(of: visibility) { _, value in
            picking = false
            anchor?.clear()
            if lastChange?.isCurrent(value, version: store.generation) != true { lastChange = nil }
        }
        .alert(GanttVisibilityUI.failed, isPresented: Binding(get: { changeIssue != nil },
                                                              set: { if !$0 { changeIssue = nil } })) {
            Button(GanttVisibilityUI.title) { managing = display }
            Button(PlannerLayout.cancel, role: .cancel) {}
        } message: { Text(changeIssue ?? "") }
        .sheet(item: $managing) { opened in
            GanttVisibilitySheet(projects: opened.snapshot.projection.projects,
                                 items: store.items, catalog: opened.request.omni ? store.catalog : nil,
                                 scoped: opened.snapshot.projection.workScope.active,
                                 reserved: opened.listing.reservedHidden.count,
                                 initial: opened.listing.visibility, current: opened.request == request) {
                try saveVisibility($0, for: opened.request)
            }.paperTint()
        }
        .onChange(of: editingSchedule) { _, editing in sheetChanged(editing) }
        .onDisappear {
            sheetChanged(false)
            lastChange = nil
            anchor?.clear()
        }
        .sheet(isPresented: $picking) {
            if let display, Self.sameScope(display.request, request) {
                PlanGroupChooser(group: .project, buckets: display.listing.buckets, selected: $selection.projects)
                    .paperTint()
            }
        }
    }

    // Only reuse the previous table during a fold or a clock tick, so its
    // scroll position survives. Never show another customer's cached rows.
    private static func sameSource(_ lhs: Request, _ rhs: Request) -> Bool {
        lhs.version == rhs.version && lhs.filter == rhs.filter && lhs.omni == rhs.omni &&
        lhs.zoom == rhs.zoom && lhs.zone == rhs.zone &&
        lhs.calendarEnabled == rhs.calendarEnabled && lhs.calendarReadable == rhs.calendarReadable &&
        lhs.calendarSettings == rhs.calendarSettings
    }

    private static func sameScope(_ lhs: Request, _ rhs: Request) -> Bool {
        sameSource(lhs, rhs) && (!rhs.calendarEnabled || lhs.clock == rhs.clock) && lhs.selection.projects == rhs.selection.projects && lhs.visibility == rhs.visibility
    }

    private func saveVisibility(_ draft: GanttVisibility, for expected: Request) throws {
        guard request == expected, let display, display.request == expected else { throw GanttVisibility.stale }
        let value = try display.listing.merging(draft)
        guard let change = try GanttVisibility.Change(previous: visibility, next: value, version: expected.version)
        else { return }
        lastChange = change
        visibility = change.applied
        PlanArchivePolicy.log.info("Gantt visibility changed, manual count \(value.hidden.count, privacy: .public)")
    }

    private var undoAction: (() -> Void)? {
        guard let change = lastChange, change.isCurrent(visibility, version: store.generation) else { return nil }
        return {
            do {
                let previous = try change.restore(visibility, version: store.generation)
                lastChange = nil
                visibility = previous
                PlanArchivePolicy.log.info("Restored previous Gantt visibility")
            } catch {
                changeIssue = error.localizedDescription
                PlanArchivePolicy.log.warning("Rejected expired Gantt visibility undo")
            }
        }
    }

    private func hide(_ id: String, in listing: GanttListing) {
        guard let display, display.listing.id == listing.id, GanttVisibility.canHide(id),
              listing.buckets.contains(where: { $0.id == id }) else { return }
        var value = listing.visibility
        value.hidden.insert(id)
        do { try saveVisibility(value, for: display.request) }
        catch { changeIssue = error.localizedDescription }
    }

    private func toolbar(_ listing: GanttListing?) -> some View {
        HStack(spacing: MistLayout.gap) {
            let period = listing?.period ?? display?.listing.period
            let previous = period?.shifted(by: WeekPolicy.prior)
            let next = period?.shifted(by: WeekPolicy.next)
            IconButton(UI.back, UI.previous) {
                if let previous { filter.focus = previous }
            }.disabled(previous == nil || listing == nil)
            Text(period?.title ?? "").lineLimit(1).monospacedDigit().fontWeight(.medium)
            IconButton(UI.closed, UI.next) {
                if let next { filter.focus = next }
            }.disabled(next == nil || listing == nil)
            Button(UI.today) { filter.focus = PlanPolicy.calendar.startOfDay(for: .now) }
                .buttonStyle(.plain).foregroundStyle(Ink.accent)
            Spacer(minLength: .zero)
            if !filter.selected.isEmpty {
                Button {
                    filter.selected.removeAll()
                    selection = GanttSelection()
                } label: {
                    Label(UI.group(store.preferences.group, count: filter.selected.count), systemImage: UI.reset)
                }.buttonStyle(.plain).help(UI.clearGroup)
            }
            GanttVisibilityButton(listing: listing) { managing = display }
            Menu {
                Button("查找任务空档…") {
                    guard let display, display.request == request else { return }
                    slotPage = display
                }.disabled(listing == nil)
                Toggle("标记关键路径与时差", isOn: $showPaths)
                Divider()
                Button("关") { baselineMode = .off }
                Button("初始计划") { baselineMode = .originalPlan }
                Divider()
                Button(currentBaseline == nil ? "捕获当前可见排期" : "用当前排期替换本次快照") {
                    guard let listing, display?.request == request else { return }
                    let capture = GanttBaselineCapture(listing: listing)
                    guard !capture.spans.isEmpty else { return }
                    currentBaseline = capture
                    baselineMode = .captured
                }
                .disabled(listing?.lines.contains {
                    if case .task(let row, _) = $0 { return row.planned != nil && row.scheduleSpan != nil }
                    return false
                } != true)
                if currentBaseline != nil {
                    Button("本次快照（离开甘特图后清除）") { baselineMode = .captured }
                }
                if !store.weeks.isEmpty {
                    Divider()
                    ForEach(store.weeks.sorted { $0.start > $1.start }.prefix(12)) { week in
                        Button("\(week.start.formatted(Desktop.dateFormat)) 周快照") {
                            baselineMode = .weekSnapshot(week.start)
                        }
                    }
                }
            } label: {
                Label(baselineMode.label, systemImage: "clock.arrow.2.circlepath")
            }
            .fixedSize()
            .help("查找任务空档，标记关键路径与时差，对比初始计划、本次可见排期或已保存的周快照")
            Button {
                prepareExport()
            } label: {
                Label("导出…", systemImage: "square.and.arrow.up")
            }
            .fixedSize()
            .disabled(listing?.lines.isEmpty != false)
            .help("导出当前可见甘特图为分页矢量 PDF 或 2× PNG 长图")
            Button {
                picking = true
            } label: {
                Label(selection.projects.isEmpty ? UI.allProjects : UI.count(selection.projects.count), systemImage: UI.folder)
            }
            .help(UI.projects).disabled(listing?.buckets.isEmpty != false)
            if !selection.projects.isEmpty {
                IconButton(UI.reset, UI.clearProjects) { selection.projects.removeAll() }
            }
            HStack(spacing: .zero) {
                ForEach(GanttZoom.allCases) { mode in
                    Button {
                        zoom = mode
                    } label: {
                        Text(mode.rawValue)
                            .frame(width: UI.segmentWidth, height: ControlLayout.height)
                            .background(mode == zoom ? GanttPalette.primary : Color.clear,
                                        in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                            .foregroundStyle(mode == zoom ? GanttPalette.onBlock : Ink.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(mode.rawValue + UI.scale)
                    .accessibilityAddTraits(mode == zoom ? .isSelected : [])
                    .help(mode.rawValue + UI.scale)
                }
            }
            .padding(UI.textGap)
            .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius + UI.textGap))
            .accessibilityElement(children: .contain).accessibilityLabel(UI.controls)
            if create != nil {
                Button {
                    if let listing, let projects = listing.creationProjects { startCreation(in: listing, projects: projects) }
                } label: {
                    Label(UI.create, systemImage: UI.createIcon)
                }
                .themedPrimary().fixedSize().disabled(listing?.creationProjects == nil)
            }
        }
        .font(.callout).padding(.horizontal, PlannerLayout.margin).frame(height: UI.strip)
    }

    private func startCreation(in listing: GanttListing, projects: Set<String>) {
        guard let create, display?.listing.id == listing.id, display?.request == request else { return }
        PlanArchivePolicy.log.debug("Gantt creation requested, projects=\(projects.count)")
        create(listing.period.focus, projects)
    }

    private func reveal(_ id: UUID, in listing: GanttListing) async {
        guard let display, display.listing.id == listing.id, display.request == request else { return }
        let projection = display.snapshot.projection, selected = display.request.selection
        let worker = Task.detached(priority: .userInitiated) {
            try listing.locate(id, in: projection, selection: selected)
        }
        do {
            let location = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                 onCancel: { worker.cancel() })
            guard !Task.isCancelled, self.display?.listing.id == listing.id,
                  request == display.request, createdID == id else { return }
            switch location {
            case .expand(let next):
                selection = next
                return // Recompute the row index in the expanded listing.
            case .visible(let row):
                highlight = Highlight(listing: listing.id, row: row)
            case .outside:
                highlight = nil
                anchor?.clear()
            }
            PlanArchivePolicy.log.debug("Gantt saved row visible=\(location != .outside)")
            creationVisibility?(id, location != .outside)
        } catch is CancellationError {} catch {
            PlanArchivePolicy.log.error("Failed to locate saved Gantt row")
        }
    }

    private func foldProject(_ id: String) {
        guard display?.request == request else { return }
        if selection.folded.remove(id) == nil { selection.folded.insert(id) }
    }

    private func foldTask(_ id: UUID) {
        guard display?.request == request else { return }
        if selection.collapsed.remove(id) == nil { selection.collapsed.insert(id) }
    }

    private func prepareExport() {
        guard let display, display.request == request, !display.listing.lines.isEmpty else { return }
        let listing = display.listing
        let baselines = display.metrics.baselines
        let graph = display.metrics.graph
        let loads = display.metrics.loads
        let scopeParts = [
            filter.source?.label ?? "全部来源",
            selection.projects.isEmpty ? "全部可见项目" : "已选 \(selection.projects.count) 个项目",
            baselineMode == .off ? nil : baselineMode.label
        ].compactMap { $0 }.joined(separator: " · ")

        exportSnapshot = GanttExportDocument(
            title: "纸屿甘特图",
            scopeSummary: scopeParts,
            periodTitle: listing.period.title,
            zoomLabel: listing.period.zoom.rawValue,
            exportedAt: .now,
            listing: listing,
            graph: graph,
            baselines: baselines,
            workload: loads,
            capacitySettings: store.preferences.effectiveCapacity,
            workloadMode: workloadMode
        )
    }

    private func load(_ input: Request) async {
        guard input.version == store.generation else { return }
        issue = nil
        let items = store.items, catalog = input.omni ? store.catalog : nil, preferences = store.preferences
        let projectDocs = store.projectDocuments
        let derivedCache = store.derivedCache
        // Folding only changes the visible rows. Keep the validated hierarchy,
        // project counts and next deadline from this exact input generation.
        let cached = display.flatMap { previous in
            Self.sameSource(previous.request, input) && previous.request.clock == input.clock
                ? previous.snapshot : nil
        }
        let capture = currentBaseline, weeks = store.weeks, dependencies = store.dependencies
        let archive = GanttLagArchive(home: store.reportHome)
        let worker = Task.detached(priority: .userInitiated) {
            let options = try GanttVisibility.decode(input.visibility)
            func prepare(_ snapshot: Snapshot, _ listing: GanttListing) throws -> Display {
                // A damaged optional analysis must not hide the entire Gantt table.
                let lags = input.critical ? try? archive.read(version: input.version, items: items,
                                                              dependencies: dependencies) : nil
                try Task.checkCancellation()
                let metrics = try GanttMetrics(listing: listing, projection: snapshot.projection,
                    items: items, catalog: catalog, dependencies: dependencies, sequential: input.sequential,
                    mode: input.baseline, weeks: weeks, capture: capture, settings: preferences.effectiveCapacity,
                    busy: snapshot.calendar.spans, lags: lags)
                return Display(request: input, snapshot: snapshot, listing: listing, metrics: metrics)
            }
            if let cached, cached.refresh > .now {
                return try prepare(cached, GanttListing(period: cached.period, projection: cached.projection,
                                                 selection: input.selection, visibility: options))
            }
            let now = Date.now
            let period = try GanttPeriod(focus: input.filter.focus, zoom: input.zoom, now: now, timeZone: input.zone)
            let derived = try await derivedCache.snapshot(
                items: items, catalog: catalog, preferences: preferences, dependencies: dependencies,
                generation: input.version, enabled: input.omni, now: now, zone: input.zone, surface: .gantt
            )
            let projection = try GanttProjection.make(items: items, catalog: catalog, preferences: preferences,
                                                      filter: input.filter, interval: period.interval, now: now,
                                                      projectDocuments: projectDocs, dependencies: dependencies,
                                                      generation: input.version, derivedSnapshot: derived)
            let listing = try GanttListing(period: period, projection: projection, selection: input.selection,
                                           visibility: options)
            guard var refresh = PlanPolicy.calendar.dateInterval(of: .day, for: now)?.end else {
                throw PlanPolicy.invalid
            }
            for row in projection.projects.flatMap(\.rows) where row.item.status != .done {
                if let due = row.effectiveDue, due >= now {
                    refresh = min(refresh, due.addingTimeInterval(OmniTodayIndex.afterDeadline))
                }
            }
            let calendar = input.calendarEnabled ? CalendarBusyFeed.query(period.interval) : .init(status: .off)
            return try prepare(Snapshot(period: period, projection: projection,
                                        calendar: calendar, refresh: refresh), listing)
        }
        do {
            let next = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                           onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == input else { return }
            let snapshot = next.snapshot, listing = next.listing
            display = next
            PlanArchivePolicy.log.debug("Gantt ready, rows=\(listing.lines.count), projects=\(listing.buckets.count)")
            try await Task.sleep(for: .seconds(max(OmniTodayUI.minRefresh, snapshot.refresh.timeIntervalSinceNow)))
            if !Task.isCancelled, request == input { clock = .now }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, request == input else { return }
            display = nil
            issue = error.localizedDescription
            PlanArchivePolicy.log.error("Could not project Gantt snapshot")
        }
    }
}
