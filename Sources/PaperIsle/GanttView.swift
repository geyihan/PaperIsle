import AppKit
import SwiftUI
import IsleCore
import OSLog

enum GanttUI {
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
    static let windowHelp = "从计划日到截止日。只有计划日的任务只标出当天。"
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
    private struct Request: Equatable {
        let version: UUID
        let filter: PlanFilter
        let omni: Bool
        let selection: GanttSelection
        let visibility: String
        let zoom: GanttZoom
        let clock: Date
        let zone: TimeZone
    }
    private struct Snapshot: Sendable {
        let period: GanttPeriod
        let projection: GanttProjection
        let refresh: Date
    }
    private struct Display: Identifiable {
        var id: UUID { listing.id }
        let request: Request
        let snapshot: Snapshot
        let listing: GanttListing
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
    @Binding var filter: PlanFilter
    @Binding var zoom: GanttZoom
    @Binding var selection: GanttSelection
    let omniEnabled: Bool
    let edit: (PlanItem) -> Void
    let workAction: (GanttWorkAction, String, GanttListing, UUID) -> Void
    var create: ((Date?, Set<String>) -> Void)? = nil
    var createdID: UUID? = nil
    var creationVisibility: ((UUID, Bool) -> Void)? = nil
    var anchor: GanttScrollAnchor? = nil
    var move: ((PlanItem, Date, UUID, String) -> Void)? = nil
    @AppStorage(GanttUI.projectColorsKey) private var colorByProject = false
    @AppStorage(GanttVisibility.storageKey) private var visibility = ""
    @AppStorage(PlanCreationUI.showOriginsKey) private var showOrigins = false
    @UIState private var highlight: Highlight?
    @UIState private var picking = false
    @UIState private var managing: Display?
    @UIState private var lastChange: GanttVisibility.Change?
    @UIState private var changeIssue: String?
    @UIState private var clock = Date.now
    @UIState private var display: Display?
    @UIState private var issue: String?

    private var request: Request {
        Request(version: store.generation, filter: filter, omni: omniEnabled, selection: selection,
                visibility: visibility, zoom: zoom, clock: clock, zone: .current)
    }

    var body: some View {
        let input = request
        let page = display?.request == input ? display?.listing : nil
        VStack(spacing: .zero) {
            toolbar(page)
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
                    VStack(spacing: .zero) {
                        GanttHeader(period: listing.period)
                        Divider()
                        GanttTable(listing: listing, colorByProject: colorByProject,
                                   showOrigins: showOrigins || filter.customer?.sources == .all,
                                   highlightedRow: highlight?.listing == listing.id ? highlight?.row : nil,
                                   createProject: create == nil ? nil : { project in
                                       startCreation(in: listing, projects: [project])
                                   },
                                   anchor: anchor,
                                   move: move == nil ? nil : { item, day in
                                       guard self.display?.listing.id == listing.id,
                                             request == display.request, store.generation == input.version else { return }
                                       // Use the current directory and same-name suffix already
                                       // shown by this listing, not a stale path on a local task.
                                       let key = GanttProjection.projectKey(for: item)
                                       guard let project = listing.buckets.first(where: { $0.id == key }) else { return }
                                       move?(item, day, input.version, project.label)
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
            GanttLegend(colorByProject: $colorByProject, zoom: zoom, undoVisibility: undoAction)
        }
        .task(id: input) { await load(input) }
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
        .onDisappear { lastChange = nil; anchor?.clear() }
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
        lhs.zoom == rhs.zoom && lhs.zone == rhs.zone
    }

    private static func sameScope(_ lhs: Request, _ rhs: Request) -> Bool {
        sameSource(lhs, rhs) && lhs.selection.projects == rhs.selection.projects && lhs.visibility == rhs.visibility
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

    private func load(_ input: Request) async {
        issue = nil
        let items = store.items, catalog = input.omni ? store.catalog : nil, preferences = store.preferences
        // Folding only changes the visible rows. Keep the validated hierarchy,
        // project counts and next deadline from this exact input generation.
        let cached = display.flatMap { previous in
            Self.sameSource(previous.request, input) && previous.request.clock == input.clock
                ? previous.snapshot : nil
        }
        let worker = Task.detached(priority: .userInitiated) {
            let options = try GanttVisibility.decode(input.visibility)
            if let cached, cached.refresh > .now {
                return (cached, try GanttListing(period: cached.period, projection: cached.projection,
                                                 selection: input.selection, visibility: options))
            }
            let now = Date.now
            let period = try GanttPeriod(focus: input.filter.focus, zoom: input.zoom, now: now, timeZone: input.zone)
            let projection = try GanttProjection.make(items: items, catalog: catalog, preferences: preferences,
                                                      filter: input.filter, interval: period.interval, now: now)
            let listing = try GanttListing(period: period, projection: projection, selection: input.selection,
                                           visibility: options)
            guard var refresh = PlanPolicy.calendar.dateInterval(of: .day, for: now)?.end else {
                throw PlanPolicy.invalid
            }
            for item in items where item.status != .done {
                if let due = item.due, due >= now {
                    refresh = min(refresh, due.addingTimeInterval(OmniTodayIndex.afterDeadline))
                }
            }
            return (Snapshot(period: period, projection: projection, refresh: refresh), listing)
        }
        do {
            let (snapshot, listing) = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                           onCancel: { worker.cancel() })
            guard !Task.isCancelled, request == input else { return }
            display = Display(request: input, snapshot: snapshot, listing: listing)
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
