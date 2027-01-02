import AppKit
import SwiftUI
import CoreTransferable
import IsleCore
import IslePlanning
import OSLog

enum TaskBoardUI {
    static let title = "任务看板", icon = "rectangle.split.3x1"
    static let views = "任务看板、四象限与甘特图"
    static let key: KeyEquivalent = "5", shortcut = "任务看板 ⌥⌘5"
    static let hint = "同级任务可拖动排序 · 跨列只移动所选任务，不改变上级、排期、完成状态和外部标签"
    static let regularWidth: CGFloat = 192, maxWidth: CGFloat = 360, searchWidth: CGFloat = 280
    static let minWidth = (PlannerLayout.min.width - MistLayout.interval) /
        CGFloat(TaskBoardLane.allCases.count + single) - MistLayout.interval
    static let settingsWidth: CGFloat = 530, nameWidth: CGFloat = 122
    static let defaultLimit = 5, titleLines = 3, single = 1
    static let priorityTint = 0.12
    static let maxMatches = 40
    static let bindingWidth: CGFloat = 396, bindingHeight: CGFloat = 245
    static let delay = Duration.milliseconds(140)
    static let minimumRefresh: TimeInterval = 0.25
    static let showDoneKey = "PaperIsle.taskBoard.showDone"
    static let showDoneByDefault = true
    static let doneToggle = "显示已完成列"
    static let doneHint = "按实际完成日 · 不占在制名额"
    static let estimatedLoad = "可见任务总估时"
    static let sortHelp = "按预设查看时保留手动位置。切回手动后可拖动卡片和调整列归属。"
    static let compactSearchWidth: CGFloat = 158
    static let atLimit = "已满"
    static let nearingLimit = "接近上限"
    static let sortKey = "PaperIsle.taskBoard.sortPreset"
    static let sortTitle = "排序"
    static let sortManualHint = "手动排序才能拖拽"
    static let closedHint = "项目已完成，仅供查看。"
    static let empty = "当前暂无任务"
    static let filteredEmpty = "当前筛选条件下没有可见任务"
    static let onlyFinishedHidden = "当前任务均已完成，已完成列已隐藏"
    static let clearSearch = "清除搜索"
    static let clearFilter = "清除分组筛选"
    static let goalFilter = "按目标筛选"
    static let allGoals = "全部目标"
    static let clearGoal = "清除目标筛选"
    static let unavailableGoal = "目标已失效"
    static let selectedCount = "已选"
    static let selectAllKey: KeyEquivalent = "a"
    static let completeSelected = "完成所选"
    static let clearSelected = "清除选择"
    static let selectAll = "全选可见任务"
    static let invertSelected = "反选可见任务"
    static let batchActions = "批量操作"
    static let moveSelected = "移动所选"
    static let undoMove = "撤销上次移动"
    static func revealDone(_ count: Int) -> String { "显示已隐藏的 \(count) 项已完成任务" }

    enum EmptyState: Equatable, Sendable {
        case filtered(hasQuery: Bool, hasFilter: Bool)
        case onlyFinishedHidden(Int)
        case empty
    }

    static func emptyState(query: String, hasFilter: Bool, showDone: Bool,
                           projection: TaskBoardProjection) -> EmptyState? {
        emptyState(query: query, hasFilter: hasFilter, showDone: showDone,
                   displayedEmpty: projection.displayed.isEmpty,
                   onlyFinished: projection.onlyFinished,
                   doneCount: projection.done.count)
    }

    static func emptyState(query: String, hasFilter: Bool, showDone: Bool,
                           displayedEmpty: Bool, onlyFinished: Bool, doneCount: Int) -> EmptyState? {
        if displayedEmpty {
            let hasQuery = !query.isEmpty
            return hasQuery || hasFilter ? .filtered(hasQuery: hasQuery, hasFilter: hasFilter) : .empty
        }
        if !showDone && onlyFinished && doneCount > .zero {
            return .onlyFinishedHidden(doneCount)
        }
        return nil
    }

    static func columnWidth(viewport: CGFloat, showDone: Bool) -> CGFloat {
        let count = CGFloat(TaskBoardLane.allCases.count + (showDone ? single : .zero))
        let available = (viewport + MistLayout.interval) / count - MistLayout.interval
        return min(maxWidth, max(minWidth, available))
    }
}

struct TaskBoardTransfer: Codable, Transferable {
    let boardSession: UUID
    let instance: UUID
    private static let maxBytes = 160

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .paperIslePlanSchedule) { value in
            try JSONEncoder().encode(value)
        } importing: { bytes in
            guard !bytes.isEmpty, bytes.count <= maxBytes else { throw TaskBoardPolicy.stale }
            return try JSONDecoder().decode(Self.self, from: bytes)
        }.visibility(.ownProcess)
    }

    static func resolve(_ values: [Self], on session: UUID) throws -> UUID {
        guard values.count == TaskBoardUI.single, let payload = values.first,
              payload.boardSession == session else { throw TaskBoardPolicy.stale }
        return payload.instance
    }
}

struct TaskBoardUndo {
    let instances: [UUID]
    let version: UUID
    let enabled: Bool
    let before: TaskBoardState
    let after: TaskBoardState
    // Waiting rules can change column occupancy without a plan revision.
    var waitingTag: String?

    var instance: UUID? { instances.first }

    init(instances: [UUID], version: UUID, enabled: Bool, before: TaskBoardState,
         after: TaskBoardState, waitingTag: String? = nil) {
        self.instances = instances
        self.version = version
        self.enabled = enabled
        self.before = before
        self.after = after
        self.waitingTag = waitingTag
    }

    init(instance: UUID, version: UUID, enabled: Bool, before: TaskBoardState,
         after: TaskBoardState, waitingTag: String? = nil) {
        self.init(instances: [instance], version: version, enabled: enabled,
                  before: before, after: after, waitingTag: waitingTag)
    }

    func restoring(_ state: TaskBoardState, scope: TaskBoardScope,
                   projection: TaskBoardProjection) throws -> TaskBoardState {
        guard version == scope.version, enabled == scope.enabled, waitingTag == scope.waitingTag,
              state == after, after.revision != nil,
              !instances.isEmpty,
              instances.allSatisfy({ projection.displayed.contains($0) && projection.location[$0] != nil }) else {
            throw TaskBoardPolicy.stale
        }
        var next = state
        next.columns = before.columns
        try next.validate()
        return next
    }
}

struct TaskBoardView: View {
    typealias UI = TaskBoardUI
    struct Input: Equatable, Sendable {
        let version: UUID
        let enabled: Bool
        let filter: PlanFilter
        let rules: ActionRules
        let zone: TimeZone
        let clock: Date
        var context: PlanRequest? = nil
        var pending = false
    }
    struct GoalSelection: Equatable, Sendable {
        let goalID: UUID
        let cycleID: UUID?
        let generation: UUID
        let mountedLibraries: Set<UUID>
        let weekScope: TaskBoardProjection.WeekScope
    }
    struct Request: Equatable, Sendable {
        let input: Input
        let query: String
        let reload: UUID
        let sort: TaskBoardSortPreset
        var period: TaskBoardPeriod
        let goal: GoalSelection?

        init(input: Input, query: String, reload: UUID, sort: TaskBoardSortPreset = .manual,
             period: TaskBoardPeriod = .init(), goal: GoalSelection? = nil) {
            self.input = input
            self.query = query
            self.reload = reload
            self.sort = sort
            self.period = period
            self.goal = goal
        }

        // Keep scroll positions through a minute tick or a local move. A
        // different scope, authorization, search or plan must hide old rows.
        func keepsLayout(for next: Self) -> Bool {
            goal == next.goal && input.version == next.input.version && input.enabled == next.input.enabled &&
                input.filter == next.input.filter && input.rules == next.input.rules &&
                input.context == next.input.context && input.pending == next.input.pending &&
                input.zone == next.input.zone && query == next.query && sort == next.sort && period == next.period
        }
    }
    struct Page: Identifiable, Sendable {
        let id = UUID()
        let request: Request
        let scope: TaskBoardScope
        let snapshot: TaskBoardArchive.Snapshot
        let projection: TaskBoardProjection
        var priorities: PlanQuadrantPage? = nil
        var completion: OmniCompletionAccess = .disabled

        @MainActor
        func hidesSelection(_ inspector: PlanTaskInspectorState?, current: Request, showDone: Bool,
                            folds: TaskBoardFolds = .init()) -> Bool {
            // Only a confirmed result can retire an inspector. In particular,
            // a heartbeat at midnight must never discard local edits.
            guard request == current, let inspector, !inspector.protectsInput, inspector.pending == nil,
                  let selected = inspector.item else { return false }
            let key = selected.reviewIdentity
            guard let row = scope.cards[key], row.item.id == selected.id, !row.isHistorical, !row.closedProject,
                  projection.displayed.contains(key) else { return true }
            return (row.finished && !showDone) || folds.hides(key, projection: projection)
        }
    }

    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let filter: PlanFilter
    let clearSelection: () -> Void
    let edit: (PlanItem) -> Void
    var canMutate: () -> Bool = { true }
    var reader = OmniPlanReader()
    var sheetChanged: (Bool) -> Void = { _ in }
    var inspector: PlanTaskInspectorState? = nil
    @UIState var period = TaskBoardPeriod()
    @UIState var query = ""
    var links: PlannerBoardActions? = nil
    var displayRevision: UUID? = nil
    @UIState private var externalCompletion: Completion?
    @UIState private var reload = UUID()
    @UIState private var clock = Date()
    @UIState private var clockZone = TimeZone.current
    @UIState private var page: Page?
    @UIState private var loadReadout = PlannerCapacityReadout.hidden
    @UIState private var configuration: Page?
    @UIState private var problem: String?
    @AppStorage(TaskBoardUI.showDoneKey) private var showDone = TaskBoardUI.showDoneByDefault
    @UIState private var undo: TaskBoardUndo?
    @UIState private var proposal: TaskBoardTagPlan?
    @UIState private var tagPage: UUID?
    @UIState private var tagResult: String?
    @UIState private var choices = TaskBoardTags()
    @UIState private var folds = TaskBoardFolds()
    @UIState private var revealAfterMove: UUID?
    @UIState private var boardSelection = TaskBoardSelection()
    @UIState private var completingSelection = false
    @UIState private var dropLane: TaskBoardLane?
    @UIState private var lastDropScroll = Date.distantPast
    @FocusState private var focusedCardID: UUID?
    private enum WeekUI {
        static let all = "所有周"
        static let unassigned = "未定周"
        static let calendar = "跟随日期"
        static let icon = "calendar"
        static let unscheduledHint = "当前按目标候选周筛选，包含未排期、跨日及已完成任务。"

        static func week(_ index: Int) -> String { "第 \(index) 周" }

        static func label(for scope: TaskBoardProjection.WeekScope) -> String {
            switch scope {
            case .calendar: return calendar
            case .all: return all
            case .unassigned: return unassigned
            case .week(let index): return week(index)
            }
        }
    }

    @UIState private var standaloneGoalID: UUID?
    @UIState private var standaloneWeekScope: TaskBoardProjection.WeekScope = .all
    private var goalFilterID: UUID? {
        get {
            if let links { return links.session.board.goalFilterID }
            return standaloneGoalID
        }
        nonmutating set {
            if let links {
                if links.session.board.goalFilterID != newValue {
                    links.session.board.weekScope = .all
                }
                links.session.board.goalFilterID = newValue
                links.session.board.target = nil
            } else {
                if standaloneGoalID != newValue {
                    standaloneWeekScope = .all
                }
                standaloneGoalID = newValue
            }
        }
    }

    private var weekScope: TaskBoardProjection.WeekScope {
        get {
            if let links { return links.session.board.weekScope }
            return standaloneWeekScope
        }
        nonmutating set {
            if let links {
                if links.session.board.weekScope != newValue { links.session.board.target = nil }
                links.session.board.weekScope = newValue
            } else {
                standaloneWeekScope = newValue
            }
        }
    }

    static func selectableCycles(_ cycles: [GoalCycle], at now: Date) -> [GoalCycle] {
        cycles.filter { cycle in
            switch cycle.effectiveStatus(at: now) {
            case .active, .scheduled, .draft:
                return true
            case .pendingReview, .archived:
                return false
            }
        }
    }

    private var cycleGoals: [GoalItem] {
        let goals = model.goals
        guard goals.issue == nil, goals.hasPersistedArchive else { return [] }
        let now = goals.clock()
        return Self.selectableCycles(goals.cycles, at: now).flatMap { goals.goals(in: $0.id) }
    }

    private var goalSelection: GoalSelection? {
        guard let goalID = goalFilterID else { return nil }
        let goals = model.goals
        let cycleID = store.issue == nil ? cycleGoals.first { $0.id == goalID }?.cycleID : nil
        return GoalSelection(goalID: goalID, cycleID: cycleID, generation: goals.generation,
                             mountedLibraries: Set(model.shelves.map(\.id)), weekScope: weekScope)
    }

    private func ignoresCalendar(for current: Request) -> Bool {
        current.goal.map { $0.weekScope != .calendar } ?? false
    }

    private func weekNumbers(for cycleID: UUID?) -> [Int] {
        let valid = GoalCyclePolicy.executionWeeksRange
        guard let cycleID,
              let weeks = model.goals.cycles.first(where: { $0.id == cycleID })?.executionWeeks,
              valid.contains(weeks) else { return [] }
        return Array(valid.lowerBound...weeks)
    }

    @ViewBuilder
    private func weekFilterMenu(_ selection: GoalSelection) -> some View {
        let weeks = weekNumbers(for: selection.cycleID)
        Menu {
            Button(WeekUI.all) { weekScope = .all }
            Button(WeekUI.unassigned) { weekScope = .unassigned }
            if !weeks.isEmpty {
                Divider()
                ForEach(weeks, id: \.self) { index in
                    Button(WeekUI.week(index)) { weekScope = .week(index) }
                }
            }
            Divider()
            Button(WeekUI.calendar) { weekScope = .calendar }
        } label: {
            Label(WeekUI.label(for: selection.weekScope), systemImage: WeekUI.icon)
        }
        .fixedSize()
    }

    private func weekHintBanner() -> some View {
        Label(WeekUI.unscheduledHint, systemImage: WeekUI.icon)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func goalOptionTitle(_ title: String, cycleID: UUID,
                                 titleCounts: [String: Int], cycleTitles: [UUID: String]) -> String {
        guard titleCounts[title, default: 0] > 1,
              let cycleTitle = cycleTitles[cycleID]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cycleTitle.isEmpty else { return title }
        return "\(title)（\(cycleTitle)）"
    }

    @AppStorage(UI.sortKey) private var sortRaw = TaskBoardSortPreset.manual.rawValue

    private var sortPreset: TaskBoardSortPreset { TaskBoardSortPreset.resolve(sortRaw) }

    private var selectedCardIDs: Set<UUID> { boardSelection.ids }

    struct Completion: Identifiable {
        let id: UUID
        let item: PlanItem
    }

    private var doneBinding: Binding<Bool> {
        Binding(get: {
            if let target = links?.session.board.target, let row = page?.scope.cards[target.execution],
               target.matches(row.item), row.finished { return true }
            return showDone
        }, set: { visible in
            links?.session.board.target = nil
            showDone = visible
        })
    }

    var archive: TaskBoardArchive { .init(home: store.reportHome) }
    var request: Request {
        Request(input: Input(version: store.generation, enabled: model.omniEnabled, filter: filter,
                             rules: model.planner.actions.values.rules, zone: .current, clock: clock,
                             context: links?.request, pending: links?.pending ?? false),
                query: query, reload: reload, sort: sortPreset, period: period, goal: goalSelection)
    }

    private func displayControls(_ current: Request, narrow: Bool) -> some View {
        HStack(spacing: narrow ? MistLayout.compact : MistLayout.gap) {
            TextField(ProjectHeadingUI.boardSearch, text: $query)
                .textFieldStyle(.roundedBorder).frame(width: narrow ? UI.compactSearchWidth : UI.searchWidth)
            if !query.isEmpty {
                Button("清空搜索", systemImage: "xmark.circle") { query = "" }.labelStyle(.iconOnly)
            }
            if let session = links?.session, session.previousBoard != nil {
                Button(PlannerCardUI.restoreFilter) {
                    folds = TaskBoardFolds()
                    session.restoreBoard()
                    session.refreshDates(now: .now, zone: .current)
                    period = session.board.period
                    query = session.board.query
                }
            }
            if !filter.selected.isEmpty { Button("清除分组筛选", action: clearSelection) }
            let goals = cycleGoals
            if !goals.isEmpty || goalFilterID != nil {
                let titleCounts = goals.reduce(into: [String: Int]()) { counts, goal in
                    counts[goal.title, default: 0] += 1
                }
                let cycleTitles = titleCounts.values.contains { $0 > 1 }
                    ? model.goals.cycles.reduce(into: [UUID: String]()) { map, cycle in
                        if map[cycle.id] == nil { map[cycle.id] = cycle.title }
                    }
                    : [:]
                Menu {
                    Button(UI.allGoals) { goalFilterID = nil }
                    if !goals.isEmpty { Divider() }
                    ForEach(goals) { goal in
                        Button(goalOptionTitle(goal.title, cycleID: goal.cycleID,
                                               titleCounts: titleCounts, cycleTitles: cycleTitles)) {
                            goalFilterID = goal.id
                        }
                    }
                } label: {
                    let title = goals.first { $0.id == goalFilterID }.map {
                        goalOptionTitle($0.title, cycleID: $0.cycleID,
                                        titleCounts: titleCounts, cycleTitles: cycleTitles)
                    }
                    Label(title ?? (goalFilterID == nil ? UI.goalFilter : UI.unavailableGoal),
                          systemImage: GoalsUI.icon)
                }
                .fixedSize()
            }
            if let goal = current.goal {
                weekFilterMenu(goal)
            }
            if !selectedCardIDs.isEmpty, page?.request == current {
                Text("\(UI.selectedCount) \(selectedCardIDs.count) 项").font(.caption).foregroundStyle(Ink.accent)
                Menu(UI.batchActions) {
                    Button(UI.completeSelected) {
                        if let page { completeSelected(page: page) }
                    }.disabled(page.map { !canCompleteSelected(page: $0) } ?? true)
                    if let page, page.request == current {
                        Divider()
                        ForEach(page.projection.lanes) { lane in
                            Button("移到「\(lane.column.title)」") {
                                moveSelected(page: page, lane: lane.id)
                            }.disabled(!canMoveSelected(page: page, lane: lane.id))
                        }
                    }
                    Divider()
                    Button(UI.invertSelected) { invertVisibleSelection(page: page) }
                    Button(UI.clearSelected, action: clearBoardSelection)
                }
            } else if let page, page.request == current, !selectableCardIDs(page).isEmpty {
                Button(UI.selectAll) { selectAllVisible(page: page) }
            }
            Spacer()
            if page?.request == current, !ignoresCalendar(for: current) { loadReadout.indicator }
            Menu {
                PlannerSortChoices(raw: $sortRaw, board: true) { clearBoardSelection() }
                if sortPreset != .manual { Text(UI.sortHelp) }
            } label: {
                Label(sortPreset == .manual ? UI.sortTitle : sortPreset.rawValue,
                      systemImage: PlannerDisplayPolicy.sortSymbol)
            }
            .disabled(!canMutate()).help(UI.sortHelp)
            if let undo, let page, page.request == current,
               undo.instances.allSatisfy(page.projection.displayed.contains) {
                PlannerUndoButton(title: UI.undoMove, icon: "arrow.uturn.backward", disabled: false) {
                    restore(undo, page: page)
                }
            }
            Toggle(UI.doneToggle, isOn: doneBinding)
            Button("列设置…", systemImage: "slider.horizontal.3") {
                choices = TaskBoardTags(catalog: model.omniEnabled ? store.catalog : nil,
                                        preferences: store.preferences, rules: current.input.rules)
                configuration = page
            }
                .disabled(page?.request != current)
        }
    }

    private func boardContent(_ current: Request) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            if ignoresCalendar(for: current) {
                weekHintBanner()
            } else {
                TaskBoardToolbar(period: $period,
                                 summary: page?.request.keepsLayout(for: current) == true ? page?.projection.summary : nil,
                                 showDone: doneBinding,
                                 doingTitle: page?.projection.lanes.first { $0.id == .doing }?.column.title
                                    ?? TaskBoardLane.doing.name)
            }
            GeometryReader { area in
                ScrollView(.horizontal, showsIndicators: false) {
                    displayControls(current, narrow: area.size.width < PlannerLayout.min.width)
                        .frame(minWidth: area.size.width, minHeight: PlannerLayout.stripHeight)
                }
            }.frame(height: PlannerLayout.stripHeight)
            if let tagResult {
                PlannerToast(message: tagResult, onDismiss: { self.tagResult = nil })
            }
            if let problem {
                HStack {
                    Text(problem).foregroundStyle(.red).lineLimit(UI.titleLines)
                    Button("重新载入") { store.reload(); reload = UUID() }
                }
            }
            if let page, page.request.keepsLayout(for: current) {
                if let state = UI.emptyState(query: query, hasFilter: !filter.selected.isEmpty || current.goal != nil,
                                             showDone: doneBinding.wrappedValue, projection: page.projection) {
                    emptyBanner(state)
                }
                columns(page)
                    .environment(\.boardGoalBadges,
                                 TaskBoardGoalBadges.make(model: model, store: store, selectedGoalID: current.goal?.goalID))
                    .disabled(page.request != current)
            } else if problem == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(MistLayout.interval)
    }

    private func monitoredBoard(_ current: Request) -> some View {
        boardContent(current)
        .task(id: current) {
            await load(current)
            guard !Task.isCancelled, request == current else { return }
            // Keep the normal availability heartbeat, but don't wait a full
            // minute when a card starts or ends just after the last tick.
            let heartbeat = current.input.clock.addingTimeInterval(ActionRules.Limits.tick)
            let midnight = PlanPolicy.calendar.dateInterval(of: .day, for: current.input.clock)?.end
            let next = min(heartbeat, page?.scope.nextChange ?? heartbeat, midnight ?? heartbeat)
            do { try await Task.sleep(for: .seconds(max(UI.minimumRefresh, next.timeIntervalSinceNow))) }
            catch { return }
            if !Task.isCancelled, request == current { refreshClock() }
        }
        .task(id: page?.id) {
            guard let page else { return }
            do {
                try await LocalArchiveFile<TaskBoardPolicy>.monitor(home: store.reportHome,
                    allowMissing: page.snapshot.state.revision == nil) { try archive.check(page.snapshot) }
            } catch {
                guard !Task.isCancelled, self.page?.id == page.id, page.request == request else { return }
                do {
                    try archive.check(page.snapshot)
                    self.page = nil
                    problem = TaskBoardPolicy.unavailable.localizedDescription
                } catch { reload = UUID() }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in refreshClock() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refreshClock() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in refreshClock() }
        // A just-saved completion or work span can be newer than the last
        // heartbeat. Re-evaluate the cutoff with the new snapshot immediately.
        .onChange(of: store.generation) { _, _ in refreshClock() }
    }

    private func observedBoard(_ current: Request) -> some View {
        monitoredBoard(current)
        .onChange(of: displayRevision) { _, _ in
            // Reuse the live view and its undo token when a template is
            // applied without switching tabs. Reset only display state.
            guard let session = links?.session else { return }
            period = session.board.period
            query = session.board.query
            folds = TaskBoardFolds()
            clearBoardSelection()
            focusedCardID = nil
            dropLane = nil
        }
        .onChange(of: page?.id) { _, _ in
            clearBoardSelection()
            dropLane = nil
            if let focusedCardID, page?.projection.displayed.contains(focusedCardID) != true {
                self.focusedCardID = nil
            }
        }
        .onChange(of: page?.hidesSelection(inspector, current: current, showDone: doneBinding.wrappedValue,
                                       folds: folds)) { _, hidden in
            if hidden == true { inspector?.close() }
        }
        .onChange(of: period) { _, value in
            folds = TaskBoardFolds()
            clearBoardSelection()
            guard let session = links?.session else { return }
            if session.board.period != value { session.board.target = nil }
            session.board.period = value
            session.board.time = clock
            session.board.zone = clockZone
        }
        .onChange(of: query) { _, value in
            folds = TaskBoardFolds()
            clearBoardSelection()
            guard let session = links?.session else { return }
            if session.board.query != value { session.board.target = nil }
            session.board.query = value
        }
        .onChange(of: current.goal) { _, _ in
            clearBoardSelection()
            dropLane = nil
            focusedCardID = nil
            externalCompletion = nil
            proposal = nil
        }
        .onChange(of: filter) { _, _ in
            folds = TaskBoardFolds()
            clearBoardSelection()
        }
        .onChange(of: configuration != nil || proposal != nil || externalCompletion != nil) { _, presented in
            sheetChanged(presented)
            if !presented { refreshClock() }
        }
        .onDisappear { sheetChanged(false) }
    }

    private func confirmCompletion(_ candidate: Completion) {
        let item = candidate.item
        guard let page, page.id == candidate.id, page.scope.cards[item.reviewIdentity]?.item == item,
              let links, !links.pending, page.completion.allows(item) else {
            problem = TaskBoardPolicy.stale.localizedDescription
            return
        }
        checked(page) { links.toggle(item) }
    }

    private func completionAlert(_ candidate: Completion) -> Alert {
        let item = candidate.item
        let title = item.status == .done ? PlannerCardUI.reopenExternal : PlannerCardUI.finishExternal
        let hint = page?.completion.hint(item) ?? PlannerCardUI.checkOriginal
        return Alert(title: Text(title), message: Text(verbatim: item.title + PlanReport.Format.paragraph + hint),
                     primaryButton: .default(Text(PlannerCardUI.confirm)) {
            confirmCompletion(candidate)
        }, secondaryButton: .cancel())
    }

    private func configuredBoard(_ current: Request) -> some View {
        observedBoard(current)
        .alert(item: $externalCompletion) { candidate in completionAlert(candidate) }
        .sheet(item: $configuration) { captured in
            if captured.request == current, page?.id == captured.id {
                TaskBoardSettings(state: captured.snapshot.state, choices: choices, templateHome: store.reportHome) { state in
                    try check(captured)
                    let prior = captured.snapshot.state.columns
                    for column in state.columns {
                        guard let binding = column.tag,
                              prior.first(where: { $0.id == column.id })?.tag != binding else { continue }
                        try model.planner.actions.checkRevision()
                        guard model.omniEnabled, choices.available[binding] != nil else { throw TaskBoardTags.invalid }
                    }
                    _ = try archive.save(state, replacing: captured.snapshot, store: store, version: captured.scope.version)
                    reload = UUID()
                }
            } else {
                Button("看板已变化，关闭列设置") { configuration = nil }
            }
        }
    }

    var body: some View {
        let current = request
        configuredBoard(current)
        .sheet(item: $proposal) { plan in
            if model.omniEnabled && plan.permit.current && page?.request == current && tagPage == page?.id {
                TaskBoardTagConfirmation(plan: plan) {
                    guard proposal?.id == plan.id, let page, tagPage == page.id else { throw TaskBoardPolicy.stale }
                    try check(page)
                    defer { model.updateOmniRefresh() }
                    try await plan.submit(store: store, settings: model.planner.actions, sync: model.omniRefresh,
                        preferences: { model.extensions }, reader: reader, checkAccess: {
                            let stamp = MaterialReviewStamp(model, customer: nil)
                            guard stamp.enabled else { throw OmniSafety.stale }
                            try stamp.checkAccess(model.files)
                        }, links: {
                            model.taskLinks.reload()
                            if let issue = model.taskLinks.issue { throw Problem(issue) }
                            return model.taskLinks.items
                        })
                    proposal = nil
                    tagResult = "已写入并核对 OmniFocus 标签。看板撤销仅还原本机位置。"
                }
            } else {
                Button("任务或授权已变化，关闭预览") { proposal = nil }
            }
        }
        .onChange(of: model.omniEnabled) { _, _ in
            configuration = nil
            externalCompletion = nil
            proposal = nil
            choices = .init()
            tagResult = nil
        }
    }

    private func refreshClock() {
        guard configuration == nil, proposal == nil, externalCompletion == nil else { return }
        let now = Date(), zone = TimeZone.current
        let updated = period.refreshed(from: links?.session.previousBoard == nil || links?.session.board.target == nil ? clock : .distantPast, zone: clockZone, to: now, zone: zone)
        if updated != period { period = updated }
        clockZone = zone
        clock = now
    }

    func check(_ captured: Page) throws {
        guard page?.id == captured.id, captured.request == request, store.issue == nil,
              !model.inProgress, !model.omniWrites.busy, canMutate() else { throw TaskBoardPolicy.stale }
        try store.checkRevision(captured.scope.version)
        try archive.check(captured.snapshot)
    }

    private func load(_ value: Request) async {
        guard value == request else { return }
        let goalLinks: [GoalTaskLink]
        if let selection = value.goal, let cycleID = selection.cycleID,
           model.goals.goals.contains(where: { $0.id == selection.goalID && $0.cycleID == cycleID }) {
            goalLinks = model.goals.links(for: cycleID)
        } else {
            goalLinks = []
        }
        let items = store.items, prefs = store.preferences, dependencies = store.dependencies
        let catalog = value.input.enabled ? store.catalog : nil
        let derivedCache = store.derivedCache
        let cached = page?.request.input == value.input ? page?.scope : nil
        let debounce = !value.query.isEmpty && page?.request.query != value.query
        let previous = page?.priorities
        let file = archive
        let task = Task.detached(priority: .userInitiated) {
            if debounce { try await Task.sleep(for: UI.delay) }
            let snapshot = try file.read()
            var derived: PlanDerivedSnapshot?
            let scope: TaskBoardScope
            if let cached {
                scope = cached
            } else {
                derived = try await derivedCache.snapshot(
                    items: items, catalog: catalog, preferences: prefs, dependencies: dependencies,
                    generation: value.input.version, enabled: value.input.enabled, now: value.input.clock,
                    zone: value.input.zone, surface: .taskBoard
                )
                scope = try TaskBoardScope(items: items, catalog: catalog, version: value.input.version,
                    enabled: value.input.enabled, preferences: prefs, dependencies: dependencies,
                    rules: value.input.rules, filter: value.input.filter, now: value.input.clock,
                    includeCompletedHistory: true, derivedSnapshot: derived)
            }
            let goalFilter = try value.goal.map { selection in
                try TaskBoardProjection.GoalFilter(
                    goalID: selection.goalID, links: goalLinks, items: items,
                    scope: prefs.workScope.resolve(catalog: catalog), omniEnabled: value.input.enabled,
                    mountedLibraries: selection.mountedLibraries, weekScope: selection.weekScope)
            }
            let projection = try TaskBoardProjection(scope: scope, state: snapshot.state, query: value.query,
                                                      period: value.period, sort: value.sort, goalFilter: goalFilter)
            var priorities: PlanQuadrantPage?
            if let context = value.input.context, var config = prefs.quadrantConfig {
                // The menu describes this execution independently of the other
                // view's date, availability and search. Retain the work scope.
                config.horizon = .allActive
                config.showCompleted = true
                config.hideUnavailable = false
                config.showUnassignedRail = true
                let input = PlanQuadrantPage.Input(request: context, config: config, query: "",
                                                   railQuery: "", pending: value.input.pending)
                if previous?.input == input { priorities = previous }
                else {
                    var priorityCalendar = PlanPolicy.calendar
                    priorityCalendar.timeZone = context.zone
                    let priorityDerived: PlanDerivedSnapshot?
                    if let derived,
                       context.version == value.input.version,
                       context.omniEnabled == value.input.enabled,
                       context.zone == value.input.zone,
                       priorityCalendar.isDate(context.today, inSameDayAs: value.input.clock),
                       priorityCalendar.isDate(derived.now, inSameDayAs: context.today) {
                        priorityDerived = derived
                    } else {
                        priorityDerived = nil
                    }
                    priorities = try? PlanQuadrantPage(input: input, items: items, preferences: prefs,
                        catalog: catalog, dependencies: dependencies, pending: input.pending, previous: previous,
                        derivedSnapshot: priorityDerived)
                }
                try Task.checkCancellation()
                if priorities == nil { PlanArchivePolicy.log.error("Board priorities unavailable") }
            }
            let access = priorities?.completion ?? OmniCompletionAccess(enabled: value.input.enabled,
                catalog: catalog, requiresRefresh: value.input.pending, items: items)
            return Page(request: value, scope: scope, snapshot: snapshot, projection: projection,
                        priorities: priorities, completion: access)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                               onCancel: { task.cancel() })
            guard !Task.isCancelled, value == request else { return }
            if let undo, undo.version != result.scope.version || undo.enabled != result.scope.enabled ||
                undo.waitingTag != result.scope.waitingTag || undo.after != result.snapshot.state { self.undo = nil }
            folds.retain(result.scope.parentTitles.keys)
            if let id = revealAfterMove {
                folds.reveal(id, in: result.projection.location[id], projection: result.projection)
                revealAfterMove = nil
            }
            page = result
            problem = nil
            loadReadout = .hidden
            revealCreation(result)
            let readout = await PlannerCapacityReadout.background {
                let interval = PlannerVisibleCapacity.interval(for: value.period)
                let visible = result.projection.displayed.compactMap { result.scope.cards[$0]?.item }
                return try PlannerVisibleCapacity.load(interval: interval, visible: visible, allItems: items,
                    catalog: catalog, dependencies: dependencies, settings: prefs.effectiveCapacity,
                    calendarEnabled: value.input.context?.calendarEnabled == true)
            }
            guard !Task.isCancelled, value == request, page?.id == result.id else { return }
            loadReadout = readout
        } catch {
            if !Task.isCancelled && value == request {
                PlanArchivePolicy.log.error("Board projection failed, unit=\(value.period.unit.rawValue)")
                page = nil
                problem = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func emptyBanner(_ state: UI.EmptyState) -> some View {
        switch state {
        case let .filtered(hasQuery, hasFilter):
            HStack(spacing: MistLayout.gap) {
                Text(UI.filteredEmpty).foregroundStyle(Ink.secondary)
                if hasQuery {
                    Button(UI.clearSearch) { query = "" }.buttonStyle(.link)
                }
                if hasFilter && !filter.selected.isEmpty {
                    Button(UI.clearFilter, action: clearSelection).buttonStyle(.link)
                }
                if goalFilterID != nil {
                    Button(UI.clearGoal) { goalFilterID = nil }.buttonStyle(.link)
                }
            }
        case let .onlyFinishedHidden(count):
            HStack(spacing: MistLayout.gap) {
                Text(UI.onlyFinishedHidden).foregroundStyle(Ink.secondary)
                Button(UI.revealDone(count)) { showDone = true }.buttonStyle(.link)
            }
        case .empty:
            Text(UI.empty).foregroundStyle(Ink.secondary)
        }
    }

    private func columns(_ page: Page) -> some View {
        GeometryReader { geometry in
            let showDone = doneBinding.wrappedValue
            let width = UI.columnWidth(viewport: geometry.size.width, showDone: showDone)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: MistLayout.interval) {
                        ForEach(page.projection.lanes) { lane in
                            column(page, lane: lane, width: width, height: geometry.size.height,
                                   horizontalScroll: { direction in
                                       scrollColumns(direction, lane: lane.id, page: page, proxy: proxy,
                                                     showDone: showDone)
                                   })
                                .frame(width: width, height: geometry.size.height)
                        }
                        if showDone {
                            column(page, lane: nil, width: width, height: geometry.size.height,
                                   horizontalScroll: { direction in
                                       scrollColumns(direction, lane: nil, page: page, proxy: proxy,
                                                     showDone: showDone)
                                   })
                                .frame(width: width, height: geometry.size.height)
                                .id(TaskBoardPolicy.finished)
                        }
                    }
                }
                .onChange(of: visibleTarget(page), initial: true) { _, key in
                    guard let key else { return }
                    let lane = key.lane
                    folds.reveal(key.execution, in: lane, projection: page.projection)
                    links?.session.board.top[lane] = key.execution
                    if let lane { proxy.scrollTo(lane, anchor: .center) }
                    else { proxy.scrollTo(TaskBoardPolicy.finished, anchor: .trailing) }
                }
                .onChange(of: showDone, initial: true) { previous, visible in
                    if visible && (!previous || page.projection.onlyFinished || page.request.period.subset == .done) {
                        proxy.scrollTo(TaskBoardPolicy.finished, anchor: .trailing)
                    }
                }
            }
        }
    }

    private func column(_ page: Page, lane: TaskBoardProjection.Lane?, width: CGFloat, height: CGFloat,
                        horizontalScroll: @escaping (TaskBoardDropDirection) -> Void) -> some View {
        let ids = lane?.shown ?? page.projection.done
        let outline = lane?.outline ?? page.projection.completedOutline
        let collapsed = folds.collapsed(in: lane?.id)
        let entries = outline.visible(collapsed: collapsed)
        let title = lane?.column.title ?? TaskBoardPolicy.finished
        let inset = width < UI.regularWidth ? MistLayout.gap : MistLayout.interval
        let estimate = lane?.shown.compactMap { page.scope.cards[$0]?.estimatedMinutes }.reduce(.zero, +) ?? .zero
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(verbatim: title).font(.headline).lineLimit(UI.single).help(title)
                Spacer()
                Text(ids.count.formatted()).monospacedDigit().foregroundStyle(Ink.secondary)
                if let links, let lane, filter.source != .markdown {
                    Button(PlannerCardUI.newTask, systemImage: PlannerCardUI.add) {
                        checked(page) {
                            links.create(period.focus, period.unit != .day,
                                         .init(lane: lane.id, revision: page.snapshot.state.revision))
                        }
                    }
                    .buttonStyle(.plain).labelStyle(.iconOnly).disabled(lane.full)
                    .help(PlannerCardUI.newTask)
                }
            }.accessibilityElement(children: .contain).accessibilityAddTraits(.isHeader)
            if let lane {
                TaskBoardLaneLoad(count: lane.all.count, limit: lane.column.limit, estimate: estimate)
            } else { Text(UI.doneHint).font(.caption).foregroundStyle(Ink.secondary) }
            Divider()
            ScrollViewReader { innerProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                        if ids.isEmpty {
                            Text("暂无任务").foregroundStyle(Ink.secondary).frame(maxWidth: .infinity)
                        }
                        ForEach(entries) { entry in
                            branch(entry, page: page, lane: lane, inset: inset,
                                   collapsed: collapsed.contains(entry.id),
                                   extent: CGSize(width: width, height: height),
                                   edgeAction: { direction in
                                       autoScroll(direction, lane: lane?.id, entries: entries,
                                                  proxy: innerProxy, horizontalScroll: horizontalScroll)
                                   })
                                .modifier(TaskBoardIndent(depth: entry.depth, inset: inset))
                                .id(entry.id)
                        }
                    }.scrollTargetLayout()
                }
                .scrollPosition(id: Binding<UUID?>(get: { links?.session.board.top[lane?.id] },
                    set: { if links?.session.board.top[lane?.id] != $0 { links?.session.board.top[lane?.id] = $0 } }),
                    anchor: .top)
                .onDrop(of: TaskBoardDropDelegate.types,
                        delegate: TaskBoardDropDelegate(
                            extent: CGSize(width: width, height: height),
                            move: { values in
                                guard let lane else { return false }
                                return move(values, page: page, lane: lane.id, before: nil)
                            },
                            targeted: { targeted in
                                dropLane = targeted ? lane?.id : nil
                            },
                            edgeAction: { direction in
                                autoScroll(direction, lane: lane?.id, entries: entries,
                                           proxy: innerProxy, horizontalScroll: horizontalScroll)
                            }))
            }
        }
        .padding(inset)
        .background((lane.map { dropLane == $0.id } == true ? Ink.accent.opacity(0.08) : Ink.chrome),
                    in: RoundedRectangle(cornerRadius: MistLayout.sidebarRadius))
        .onDrop(of: TaskBoardDropDelegate.types,
                delegate: TaskBoardDropDelegate(
                    extent: CGSize(width: width, height: height),
                    move: { values in
                        guard let lane else { return false }
                        return move(values, page: page, lane: lane.id, before: nil)
                    },
                    targeted: { targeted in
                        dropLane = targeted ? lane?.id : nil
                    },
                    edgeAction: { direction in
                        autoScroll(direction, lane: lane?.id, entries: [], proxy: nil,
                                   horizontalScroll: horizontalScroll)
                    }))
    }

    private func scrollColumns(_ direction: TaskBoardDropDirection, lane: TaskBoardLane?, page: Page,
                               proxy: ScrollViewProxy, showDone: Bool) {
        guard direction == .previousColumn || direction == .nextColumn else { return }
        var columns = page.projection.lanes.map { Optional($0.id) }
        if showDone { columns.append(nil) }
        guard let index = columns.firstIndex(of: lane) else { return }
        let next = direction == .previousColumn ? index - 1 : index + 1
        guard columns.indices.contains(next) else { return }
        withAnimation(.easeOut(duration: TaskBoardDropPolicy.animationDuration)) {
            if let target = columns[next] {
                proxy.scrollTo(target, anchor: direction == .previousColumn ? .leading : .trailing)
            } else {
                proxy.scrollTo(TaskBoardPolicy.finished, anchor: .trailing)
            }
        }
    }

    private func autoScroll(_ direction: TaskBoardDropDirection, lane: TaskBoardLane?,
                            entries: [TaskBoardOutline.Row], proxy: ScrollViewProxy?,
                            horizontalScroll: @escaping (TaskBoardDropDirection) -> Void) {
        let now = Date()
        guard now.timeIntervalSince(lastDropScroll) >= TaskBoardDropPolicy.scrollThrottle else { return }
        lastDropScroll = now
        switch direction {
        case .previousColumn, .nextColumn:
            horizontalScroll(direction)
        case .up, .down:
            guard !entries.isEmpty, let proxy else { return }
            let current = links?.session.board.top[lane]
            let currentIndex = current.flatMap { id in entries.firstIndex { $0.id == id } }
                ?? (direction == .up ? .zero : -1)
            let offset = direction == .up ? -TaskBoardDropPolicy.verticalStep : TaskBoardDropPolicy.verticalStep
            let targetIndex = min(max(currentIndex + offset, .zero), entries.count - 1)
            guard targetIndex != currentIndex || current == nil else { return }
            let target = entries[targetIndex].id
            withAnimation(.easeOut(duration: TaskBoardDropPolicy.animationDuration)) {
                proxy.scrollTo(target, anchor: .top)
            }
            if links?.session.board.top[lane] != target {
                links?.session.board.top[lane] = target
            }
        }
    }

    private func handleCardKey(_ press: KeyPress, row: TaskBoardScope.Card, page: Page) -> KeyPress.Result {
        guard page.request == request else { return .ignored }
        if press.characters.lowercased() == "a", press.modifiers == .command {
            selectAllVisible(page: page)
            return .handled
        }
        switch press.key {
        case .escape:
            if selectedCardIDs.isEmpty { focusedCardID = nil }
            else { clearBoardSelection() }
            return .handled
        case .return where press.modifiers.isEmpty:
            guard !row.isHistorical, !row.closedProject else { return .ignored }
            checked(page) { edit(row.item) }
            return .handled
        case .space:
            if press.modifiers.contains(.shift) {
                applyKeyboardSelection(to: row.id, page: page, intent: .extend)
                return .handled
            }
            if press.modifiers.contains(.command) {
                applyKeyboardSelection(to: row.id, page: page, intent: .toggle)
                return .handled
            }
            guard press.modifiers.isEmpty, !row.isHistorical, !row.closedProject else { return .ignored }
            checked(page) {
                if row.item.origin == .omniFocus { externalCompletion = .init(id: page.id, item: row.item) }
                else { links?.toggle(row.item) }
            }
            return .handled
        case .upArrow, .leftArrow, .downArrow, .rightArrow, .home, .end:
            guard press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
            let direction: TaskBoardKeyboardDirection
            switch press.key {
            case .upArrow: direction = .up
            case .downArrow: direction = .down
            case .leftArrow: direction = .left
            case .rightArrow: direction = .right
            case .home: direction = .home
            case .end: direction = .end
            default: return .ignored
            }
            moveKeyboard(row.id, page: page, direction: direction, extending: press.modifiers == .shift)
            return .handled
        default:
            return .ignored
        }
    }

    private func keyboardLayout(_ page: Page) throws -> TaskBoardKeyboardLayout {
        try TaskBoardKeyboardLayout(projection: page.projection, folds: folds, showDone: doneBinding.wrappedValue)
    }

    private func focusCard(_ id: UUID, page: Page) {
        focusedCardID = id
        let lane = page.projection.location[id]
        if links?.session.board.top[lane] != id {
            links?.session.board.top[lane] = id
        }
    }

    private func applyKeyboardSelection(to id: UUID, page: Page,
                                        intent: TaskBoardSelection.Intent) {
        do {
            let order = selectableCardIDs(page)
            guard order.contains(id) else { return }
            boardSelection = try boardSelection.applying(id, ordered: order, intent: intent)
            focusCard(id, page: page)
        } catch { problem = error.localizedDescription }
    }

    private func moveKeyboard(_ id: UUID, page: Page, direction: TaskBoardKeyboardDirection,
                              extending: Bool) {
        do {
            let layout = try keyboardLayout(page)
            let anchor = boardSelection.anchor ?? id
            let cursor = try layout.cursor(anchor: anchor, focus: id, selected: selectedCardIDs)
            let next = try layout.moved(cursor, direction: direction, extending: extending)
            focusCard(next.focus, page: page)
            let selectable = Set(selectableCardIDs(page))
            if extending {
                let selected = next.selected.intersection(selectable)
                guard !selected.isEmpty else {
                    clearBoardSelection()
                    return
                }
                let anchor = selectable.contains(next.anchor) ? next.anchor : selected.first!
                boardSelection = TaskBoardSelection(ids: selected, anchor: anchor)
            } else if selectable.contains(next.focus) {
                boardSelection = try TaskBoardSelection().applying(next.focus,
                                                                    ordered: selectableCardIDs(page),
                                                                    intent: .replace)
            } else {
                clearBoardSelection()
            }
        } catch { problem = error.localizedDescription }
    }

    private func clearBoardSelection() {
        boardSelection = boardSelection.clearing()
    }

    private func selectableCardIDs(_ page: Page) -> [UUID] {
        page.projection.lanes.flatMap { lane in
            lane.outline.cardIDs(collapsed: folds.collapsed(in: lane.id))
        }.filter { id in
            guard let card = page.scope.cards[id] else { return false }
            return !card.isHistorical && !card.closedProject
        }
    }

    private func selectAllVisible(page: Page?) {
        guard let page, page.request == request else { return }
        let ids = selectableCardIDs(page)
        guard !ids.isEmpty else { return }
        do {
            boardSelection = try TaskBoardSelection().applying(ids[0], ordered: ids, intent: .replace)
            boardSelection = try boardSelection.applying(ids[ids.count - 1], ordered: ids, intent: .extend)
        } catch { problem = error.localizedDescription }
    }

    private func invertVisibleSelection(page: Page?) {
        guard let page, page.request == request else { return }
        let ids = selectableCardIDs(page)
        guard !ids.isEmpty else { return }
        var next = boardSelection
        for id in ids {
            do { next = try next.applying(id, ordered: ids, intent: .toggle) }
            catch { problem = error.localizedDescription; return }
        }
        boardSelection = next
    }

    private func pointerSelectionIntent() -> TaskBoardSelection.Intent {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.shift) { return .extend }
        if modifiers.contains(.command) { return .toggle }
        return .replace
    }

    private func toggleSelection(_ row: TaskBoardScope.Card, page: Page) {
        guard page.request == request else { return }
        let order = selectableCardIDs(page)
        guard order.contains(row.id) else { return }
        do {
            boardSelection = try boardSelection.applying(row.id, ordered: order,
                                                         intent: pointerSelectionIntent())
        } catch { problem = error.localizedDescription }
    }

    private func completeSelected(page: Page) {
        let ids = selectedCardIDs
        guard !completingSelection, !ids.isEmpty, page.request == request, canMutate() else { return }
        completingSelection = true
        Task { @MainActor in
            defer { completingSelection = false }
            do {
                try check(page)
                let plan = try TaskBoardBatchPlan.complete(Array(ids), projection: page.projection, scope: page.scope)
                let originals = try plan.ids.map { id in
                    guard let item = page.scope.cards[id]?.item, item.reviewIdentity == id,
                          PlanCalendarMark(item: item, today: page.scope.now).toggleTarget == .done
                    else { throw TaskBoardPolicy.stale }
                    return item
                }
                try await store.completeFromBoard(originals, version: page.scope.version) {
                    guard selectedCardIDs == ids else { throw TaskBoardPolicy.stale }
                    try check(page)
                }
                if selectedCardIDs == ids { clearBoardSelection() }
                reload = UUID()
            } catch {
                problem = error.localizedDescription
                // A shortcut may have replaced the board while the archive was staged.
                links?.reportAfterLeaving(error.localizedDescription)
            }
        }
    }

    private func canCompleteSelected(page: Page) -> Bool {
        !completingSelection && page.request == request && canMutate() &&
            (try? TaskBoardBatchPlan.complete(Array(selectedCardIDs), projection: page.projection,
                                              scope: page.scope)) != nil
    }

    private func canMoveSelected(page: Page, lane: TaskBoardLane) -> Bool {
        page.request == request && sortPreset == .manual && canMutate() &&
            (try? TaskBoardBatchPlan.move(Array(selectedCardIDs), to: lane,
                                          projection: page.projection, scope: page.scope)) != nil
    }

    @ViewBuilder private func branch(_ entry: TaskBoardOutline.Row, page: Page, lane: TaskBoardProjection.Lane?,
                                     inset: CGFloat, collapsed: Bool, extent: CGSize,
                                     edgeAction: @escaping (TaskBoardDropDirection) -> Void) -> some View {
        if let title = entry.title {
            TaskBoardGroupHeader(title: title, depth: entry.depth, count: entry.count, collapsed: collapsed) {
                folds.toggle(entry.id, in: lane?.id)
                if !selectedCardIDs.isEmpty {
                    do { boardSelection = try boardSelection.reconciled(ordered: selectableCardIDs(page)) }
                    catch { clearBoardSelection() }
                }
                if let focusedCardID, folds.hides(focusedCardID, projection: page.projection) {
                    self.focusedCardID = nil
                }
            }
            .onDrop(of: TaskBoardDropDelegate.types,
                    delegate: TaskBoardDropDelegate(
                        extent: extent,
                        move: { values in
                            guard let lane else { return false }
                            return move(values, page: page, lane: lane.id, before: nil, onGroup: entry.id)
                        },
                        targeted: { targeted in
                            guard let lane else { return }
                            dropLane = targeted ? lane.id : nil
                        },
                        edgeAction: edgeAction))
        } else if let cardData = page.scope.cards[entry.id] {
            let row = page.projection.displayCard(cardData, in: page.scope)
            if let lane, sortPreset == .manual {
                let token = TaskBoardTransfer(boardSession: page.id, instance: entry.id)
                card(row, page: page, lane: lane, inset: inset)
                    .draggable(token)
                    .onDrop(of: TaskBoardDropDelegate.types,
                            delegate: TaskBoardDropDelegate(
                                extent: extent,
                                move: { values in
                                    move(values, page: page, lane: lane.id, before: entry.id)
                                },
                                targeted: { targeted in
                                    dropLane = targeted ? lane.id : nil
                                },
                                edgeAction: edgeAction))
            } else { card(row, page: page, lane: lane, inset: inset) }
        }
    }

    @discardableResult
    private func move(_ values: [TaskBoardTransfer], page: Page, lane: TaskBoardLane, before: UUID?,
                      onGroup: UUID? = nil) -> Bool {
        dropLane = nil
        do {
            guard sortPreset == .manual else { throw Problem(UI.sortManualHint) }
            let id = try TaskBoardTransfer.resolve(values, on: page.id)
            try check(page)
            let ids = selectedCardIDs.contains(id) ? Array(selectedCardIDs) : [id]
            let plan = try TaskBoardBatchPlan.move(ids, to: lane, projection: page.projection, scope: page.scope)
            return try saveBatchMove(plan, page: page, reveal: id, before: before,
                                     onGroup: plan.ids.count == UI.single ? onGroup : nil)
        } catch { problem = error.localizedDescription; return false }
    }

    private func moveSelected(page: Page, lane: TaskBoardLane) {
        guard page.request == request, !selectedCardIDs.isEmpty else { return }
        do {
            try check(page)
            let plan = try TaskBoardBatchPlan.move(Array(selectedCardIDs), to: lane,
                                                   projection: page.projection, scope: page.scope)
            _ = try saveBatchMove(plan, page: page, reveal: plan.ids.first)
        } catch { problem = error.localizedDescription }
    }

    private func saveBatchMove(_ plan: TaskBoardBatchPlan, page: Page, reveal: UUID?,
                               before: UUID? = nil, onGroup: UUID? = nil) throws -> Bool {
        guard sortPreset == .manual else { throw Problem(UI.sortManualHint) }
        guard let lane = plan.destination else { throw TaskBoardPolicy.stale }
        var state = page.snapshot.state
        for id in plan.ids {
            let projection = try TaskBoardProjection(scope: page.scope, state: state, query: query,
                                                     period: period, goalFilter: page.projection.goalFilter)
            state = try projection.moving(id, to: lane, before: before, onGroup: onGroup)
        }
        guard state != page.snapshot.state else { return false }
        try savePlacement(state, page: page, instances: plan.ids, reveal: reveal, lane: lane)
        return true
    }

    @discardableResult
    private func savePlacement(_ state: TaskBoardState, page: Page, instances: [UUID],
                               reveal: UUID?, lane: TaskBoardLane) throws -> TaskBoardArchive.Snapshot {
        let saved = try archive.save(state, replacing: page.snapshot, store: store, version: page.scope.version)
        undo = .init(instances: instances, version: page.scope.version, enabled: page.scope.enabled,
                     before: page.snapshot.state, after: saved.state, waitingTag: page.scope.waitingTag)
        revealAfterMove = reveal
        clearBoardSelection()
        period.revealMove(to: lane)
        reload = UUID()
        return saved
    }

    private func restore(_ undo: TaskBoardUndo, page: Page) {
        do {
            try check(page)
            let next = try undo.restoring(page.snapshot.state, scope: page.scope, projection: page.projection)
            _ = try archive.save(next, replacing: page.snapshot, store: store, version: page.scope.version)
            revealAfterMove = undo.instances.first
            self.undo = nil
            reload = UUID()
        } catch { problem = error.localizedDescription }
    }

    @ViewBuilder private func operations(_ id: UUID, page: Page, lane: TaskBoardProjection.Lane) -> some View {
        let token = TaskBoardTransfer(boardSession: page.id, instance: id)
        if let links, let card = page.scope.cards[id], !card.isHistorical, !card.closedProject, !card.finished {
            Button(ProgressEntryUI.label(card.item)) {
                checked(page) { links.continueTask(card.item) }
            }.disabled(card.item.origin == .omniFocus && links.pending)
            ProjectHeadingMenu(item: card.item)
            Divider()
        }
        if sortPreset == .manual, let index = page.projection.ordinal[id] {
            let peers = page.projection.siblings(of: id, in: lane)
            let previous = index - UI.single, next = index + UI.single
            Button("上移") {
                guard peers.indices.contains(previous) else { return }
                move([token], page: page, lane: lane.id, before: peers[previous])
            }.disabled(!peers.indices.contains(previous))
            Button("下移") {
                guard peers.indices.contains(next) else { return }
                let following = next + UI.single
                move([token], page: page, lane: lane.id,
                     before: peers.indices.contains(following) ? peers[following] : nil)
            }.disabled(!peers.indices.contains(next))
        }
        Divider()
        ForEach(page.projection.lanes) { target in
            if target.id != lane.id {
                Button("移到「\(target.column.title)」\(target.full ? "（已满）" : "")") {
                    move([token], page: page, lane: target.id, before: nil)
                }.disabled(target.full || sortPreset != .manual)
            }
        }
        if lane.column.tag != nil, page.scope.enabled, let row = page.scope.cards[id],
           row.item.origin == .omniFocus {
            Divider()
            Button("将本列标签写入 OmniFocus…") {
                do {
                    tagResult = nil
                    try check(page)
                    guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
                    guard !model.omniRefresh.requiresRefresh else { throw OmniWritePolicy.pending }
                    let plan = try TaskBoardTagPlan(item: row.item, lane: lane.id, projection: page.projection,
                        snapshot: page.snapshot, version: page.scope.version, store: store, settings: model.planner.actions,
                        permit: model.omniRefresh.permit)
                    tagPage = page.id
                    proposal = plan
                } catch { problem = error.localizedDescription }
            }
        }
    }

    // An insertion can be projected in the automatic lane before its requested
    // lane is saved. Scroll again if the same execution changes columns.
    struct ScrollTarget: Equatable {
        let execution: UUID
        let lane: TaskBoardLane?
    }

    private func visibleTarget(_ page: Page) -> ScrollTarget? {
        guard let target = links?.session.board.target,
              let card = page.scope.cards[target.execution], target.matches(card.item),
              page.projection.displayed.contains(card.id) else { return nil }
        return ScrollTarget(execution: card.id, lane: page.projection.location[card.id])
    }

    private func revealCreation(_ page: Page) {
        guard let session = links?.session, let target = session.created else { return }
        let creation = session.creation
        session.created = nil
        session.creation = nil
        guard let row = page.scope.cards[target.execution], target.matches(row.item),
              page.scope.visible.contains(target.execution), !row.closedProject, !row.isHistorical,
              page.projection.goalFilter?.instances.contains(target.execution) != false else {
            tagResult = PlanCreationUI.outside
            return
        }
        guard page.projection.displayed.contains(target.execution) else {
            do {
                try session.locateOnBoard(row, now: page.scope.now)
                session.created = target
                session.creation = creation
                period = session.board.period
                query = session.board.query
            } catch { tagResult = PlanCreationUI.unlocated }
            return
        }
        session.board.target = target
        let more = session.continuing
        session.continuing = false
        guard let creation, !row.finished, creation.revision == page.snapshot.state.revision,
              let destination = page.projection.lanes.first(where: { $0.id == creation.lane }) else {
            if creation != nil { tagResult = PlannerCardUI.destination }
            return
        }
        var next = creation
        var count = destination.all.count
        if page.projection.location[row.id] != creation.lane {
            guard !destination.full else { tagResult = PlannerCardUI.destination; return }
            do {
                try check(page)
                let placed = try page.projection.placingCreated(row.id, in: creation.lane)
                let saved = try savePlacement(placed, page: page, instances: [row.id],
                                              reveal: row.id, lane: creation.lane)
                next = .init(lane: creation.lane, revision: saved.state.revision)
                count += UI.single
            } catch {
                problem = error.localizedDescription
                return
            }
        }
        guard more else { return }
        guard destination.column.limit.map({ count < $0 }) ?? true else {
            tagResult = InlinePlanUI.noNext
            return
        }
        links?.continueAfter(row.item, next)
    }

    private func checked(_ page: Page, action: () -> Void) {
        do {
            try check(page)
            guard inspector?.protectsInput != true, inspector?.pending == nil else { throw TaskBoardPolicy.stale }
            action()
        } catch { problem = error.localizedDescription }
    }

    private func restoreAutomatic(_ row: TaskBoardScope.Card, page: Page) {
        do {
            guard sortPreset == .manual else { throw Problem(UI.sortManualHint) }
            try check(page)
            guard page.scope.nextChange.map({ $0 > .now }) ?? true,
                  let target = page.projection.automaticTargets[row.id] else {
                refreshClock()
                throw TaskBoardPolicy.stale
            }
            let state = try page.projection.restoringAutomatic(row.id)
            let saved = try archive.save(state, replacing: page.snapshot, store: store, version: page.scope.version)
            undo = .init(instance: row.id, version: page.scope.version, enabled: page.scope.enabled,
                         before: page.snapshot.state, after: saved.state, waitingTag: page.scope.waitingTag)
            revealAfterMove = row.id
            period.revealMove(to: target)
            reload = UUID()
        } catch { problem = error.localizedDescription }
    }

    @ViewBuilder private func priority(_ row: TaskBoardScope.Card, page: Page) -> some View {
        if let links, !row.isHistorical && !row.closedProject {
            if let priorities = page.priorities, let info = priorities.row(for: row.item.id), info.item == row.item {
                let actions = links.priority(priorities, info)
                let grade = actions.source
                Menu {
                    Button(PlannerCardUI.locateQuadrant) {
                        checked(page) { links.openPriority(row.item, priorities) }
                    }
                    Divider()
                    actions.choices
                } label: {
                    HStack(spacing: MistLayout.compact) {
                        if info.conflict { Image(systemName: PlannerCardUI.unavailableSymbol).foregroundStyle(.orange) }
                        Text(grade?.numeral ?? PlannerCardUI.noPriority).fontWeight(.semibold)
                            .foregroundStyle(grade?.tint ?? Ink.secondary)
                            .padding(.horizontal, MistLayout.gap).padding(.vertical, MistLayout.compact)
                            .background((grade?.tint ?? Ink.secondary).opacity(UI.priorityTint), in: Capsule())
                        if info.inherited { Text(PlanQuadrantUI.inherited) }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize().font(.caption)
                .help(grade?.title ?? PlannerCardUI.priority)
                .accessibilityLabel(grade?.title ?? PlannerCardUI.noPriority)
            } else if store.preferences.quadrantConfig == nil {
                Button(PlannerCardUI.setup) { checked(page) { links.openPriority(row.item, nil) } }
                    .buttonStyle(.link).font(.caption)
            } else {
                Image(systemName: PlannerCardUI.unavailableSymbol).help(PlannerCardUI.priorityMissing)
            }
        }
    }

    @ViewBuilder private func progress(_ row: TaskBoardScope.Card, page: Page) -> some View {
        if let step = row.nextStep(now: page.scope.now, catalog: page.scope.enabled ? store.catalog : nil,
                                    settings: store.preferences.effectiveCapacity) {
            let allowed = links != nil && row.allowsNextStep && (row.item.origin != .omniFocus || !page.request.input.pending)
            PlanNextStepView(step: step, showProgress: true, showReminder: false,
                             perform: allowed ? { action in
                checked(page) { links?.advance(row, action, page.scope.version) }
            } : nil)
        } else if let estimate = row.estimatedMinutes {
            Text(PlannerCardUI.amount + PlanTimeModel.formatMinutes(estimate))
                .font(.caption).foregroundStyle(Ink.secondary)
        }
    }

    private func card(_ row: TaskBoardScope.Card, page: Page, lane: TaskBoardProjection.Lane?, inset: CGFloat) -> some View {
        let detail = page.projection.metrics[row.id].map {
            TaskBoardCardDetail(row, metrics: $0, period: page.request.period)
        }
        let editable = !row.isHistorical && !row.closedProject
        let pinned = page.projection.automaticTargets[row.id] != nil
        let mark = PlanCalendarMark(item: row.item, today: page.scope.now, completion: page.completion)
        let toggle: (() -> Void)? = editable && mark.canToggle && links != nil ? {
            checked(page) {
                if row.item.origin == .omniFocus { externalCompletion = .init(id: page.id, item: row.item) }
                else { links?.toggle(row.item) }
            }
        } : nil
        return TaskBoardCardFace(row: row, detail: detail, inset: inset, pinned: pinned,
            highlighted: visibleTarget(page)?.execution == row.id || selectedCardIDs.contains(row.id),
            selected: selectedCardIDs.contains(row.id),
            select: row.finished ? nil : { toggleSelection(row, page: page) },
            edit: editable ? { checked(page) { edit(row.item) } } : nil, toggle: toggle,
            reschedule: editable && !row.finished && links != nil ? { checked(page) { links?.reschedule(row.item) } } : nil,
            restore: pinned && sortPreset == .manual ? { restoreAutomatic(row, page: page) } : nil,
            priority: { priority(row, page: page) },
            actions: {
                if let lane {
                    Menu(PlannerCardUI.actionMenu, systemImage: "ellipsis.circle") {
                        operations(row.id, page: page, lane: lane)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().labelStyle(.iconOnly)
                }
            },
            progress: { progress(row, page: page) })
            .focusable()
            .focusEffectDisabled()
            .focused($focusedCardID, equals: row.id)
            .onKeyPress(keys: [.return, .space, .escape, .upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end, UI.selectAllKey], phases: .down) { press in
                handleCardKey(press, row: row, page: page)
            }
    }
}

extension ActionState {
    var boardLabel: String {
        switch self {
        case .ready: "可执行"
        case .waiting: "等待回复"
        case .blocked: "受阻"
        case .deferred: "已延后"
        case .paused: "暂停"
        case .unknown: "状态未知"
        }
    }
}

struct TaskBoardSettings: View {
    typealias UI = TaskBoardUI
    @UIState var state: TaskBoardState
    var choices = TaskBoardTags()
    var templateHome: URL? = nil
    let save: (TaskBoardState) throws -> Void
    @UIState private var picking: TaskBoardLane?
    @UIState private var issue: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text("看板列设置").font(.title2.bold())
                Spacer()
                TaskBoardColumnTemplateControl(state: $state, home: templateHome)
            }
            Text("在制上限按整个工作范围计算。调低上限不会移走已有任务。")
                .font(.callout).foregroundStyle(Ink.secondary)
            if !choices.ordered.isEmpty || state.columns.contains(where: { $0.tag != nil }) {
                Text("标签绑定仅保存在本机。移动不写入 OmniFocus，需从卡片菜单单独确认。")
                    .font(.callout).foregroundStyle(Ink.secondary)
            }
            ForEach(state.columns.indices, id: \.self) { index in
                let column = state.columns[index]
                HStack {
                    TextField(column.id.name, text: $state.columns[index].title)
                        .frame(width: UI.nameWidth).accessibilityLabel(column.id.name + "列名")
                    Toggle("限制在制", isOn: Binding(get: { column.limit != nil }, set: {
                        state.columns[index].limit = $0 ? UI.defaultLimit : nil
                    }))
                    if let limit = column.limit {
                        Stepper("\(limit) 项", value: Binding(get: { limit }, set: {
                            state.columns[index].limit = $0
                        }), in: TaskBoardPolicy.capacity)
                    }
                    Spacer()
                    Button("前移", systemImage: "chevron.up") {
                        if index > .zero { state.columns.swapAt(index, index - UI.single) }
                    }.labelStyle(.iconOnly).disabled(index == .zero)
                    Button("后移", systemImage: "chevron.down") {
                        if index < state.columns.count - UI.single { state.columns.swapAt(index, index + UI.single) }
                    }.labelStyle(.iconOnly).disabled(index == state.columns.count - UI.single)
                }
                if !choices.ordered.isEmpty || column.tag != nil {
                    HStack {
                        Button("绑定标签…") { picking = column.id }
                            .disabled(choices.ordered.isEmpty)
                        Text(verbatim: column.tag.map { choices.available[$0]?.tag.fullName ?? "绑定不可用" } ?? "未绑定")
                            .lineLimit(UI.single).truncationMode(.middle)
                        Spacer()
                        if column.tag != nil { Button("解除绑定") { state.columns[index].tag = nil } }
                    }.font(.callout)
                }
            }
            if let issue { Text(issue).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try state.validate(); try save(state); dismiss() }
                    catch { issue = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding().frame(width: UI.settingsWidth)
        .sheet(item: $picking) { lane in
            TaskBoardTagPicker(choices: choices, used: Set(state.columns.filter { $0.id != lane }.compactMap(\.tag))) { tag in
                if let i = state.columns.firstIndex(where: { $0.id == lane }) { state.columns[i].tag = tag }
                picking = nil
            }
        }
    }
}

private struct TaskBoardTagPicker: View {
    typealias UI = TaskBoardUI
    let choices: TaskBoardTags
    let used: Set<String>
    let pick: (String) -> Void
    @UIState private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let valid = (try? PlanPolicy.checkInput(query, "标签搜索", limit: PlanPolicy.maxTitle)) != nil
        let needle = valid ? query.clean : ""
        let results = Array(choices.ordered.lazy.filter {
            valid && (needle.isEmpty || $0.tag.fullName.localizedCaseInsensitiveContains(needle))
        }.prefix(UI.maxMatches + UI.single))
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("选择 OmniFocus 标签").font(.headline)
            TextField("搜索标签路径", text: $query)
            if results.isEmpty { Text("未找到可用的活动标签").foregroundStyle(Ink.secondary) }
            List(results.prefix(UI.maxMatches)) { choice in
                Button { pick(choice.id) } label: {
                    Text(verbatim: choice.tag.fullName).frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(used.contains(choice.id))
            }.frame(height: UI.bindingHeight)
            HStack {
                if results.count > UI.maxMatches { Text("仅显示前 \(UI.maxMatches) 项，请缩小搜索范围。") }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding().frame(width: UI.bindingWidth)
    }
}

private struct TaskBoardTagConfirmation: View {
    let plan: TaskBoardTagPlan
    let submit: () async throws -> Void
    @UIState private var busy = false
    @UIState private var issue: String?
    @Environment(\.dismiss) private var dismiss

    private func labels(_ tags: [PlanFacet]) -> String {
        tags.isEmpty ? "无" : tags.map(\.fullName).joined(separator: "、")
    }

    var body: some View {
        let change = plan.command
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("确认写入 OmniFocus 标签").font(.title3.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    Text(verbatim: plan.item.title).font(.headline)
                    Text(verbatim: plan.item.project?.fullName ?? PlanPolicy.unknown)
                    Divider()
                    LabeledContent("添加", value: labels(change.before.contains(change.chosen.id) ? [] : [change.chosen.tag]))
                    LabeledContent("移除", value: labels(change.removed.map(\.tag)))
                    LabeledContent("保留", value: labels(plan.item.tags.filter { change.after.contains($0.id) }))
                }
            }.frame(maxHeight: TaskBoardUI.bindingHeight)
            Text("只更改这一个任务的看板标签。撤销卡片移动不会撤销外部标签。")
                .foregroundStyle(Ink.secondary)
            if let issue { Text(issue).foregroundStyle(.red) }
            HStack {
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(issue == nil ? "取消" : "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认写入 OmniFocus") {
                    guard !busy, issue == nil else { return }
                    busy = true
                    Task { @MainActor in
                        defer { busy = false }
                        do { try await submit() } catch { issue = error.localizedDescription }
                    }
                }.disabled(issue != nil).themedPrimary()
            }
        }.padding().frame(width: TaskBoardUI.settingsWidth)
            .disabled(busy).interactiveDismissDisabled(busy)
    }
}

extension TaskBoardPeriod {
    /// A successful move out of the filtered lane would otherwise hide
    /// both the moved card and the only available undo action.
    mutating func revealMove(to lane: TaskBoardLane) {
        if subset == .doing && lane != .doing { subset = .period }
    }

    /// Follow today through sleep and midnight. For an explicitly browsed
    /// date, preserve the local date even if the system time zone changes.
    func refreshed(from previous: Date, zone oldZone: TimeZone, to now: Date, zone newZone: TimeZone) -> Self {
        var old = PlanPolicy.calendar, current = PlanPolicy.calendar
        old.timeZone = oldZone
        current.timeZone = newZone
        guard oldZone != newZone || !old.isDate(previous, inSameDayAs: now) else { return self }
        let day = old.isDate(previous, inSameDayAs: focus)
            ? current.startOfDay(for: now)
            : current.date(from: old.dateComponents([.year, .month, .day], from: focus)) ?? focus
        return Self(unit: unit, focus: day, subset: subset)
    }
}
