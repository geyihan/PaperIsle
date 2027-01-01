import SwiftUI
import IsleCore
import OSLog

struct PlanQuadrantView: View {
    private typealias UI = PlanQuadrantUI
    @ObservedObject var store: PlanStore
    let request: PlanRequest
    let requiresRefresh: Bool
    let canBuildGroup: Bool
    let insertion: PlanQuadrant?
    let entering: Bool
    let preparing: Bool
    let settingsRevision: UUID
    let clearSelection: () -> Void
    let settings: (PlanQuadrantPage, Bool) -> Void
    let save: (PlanQuadrantPage, PlanQuadrantConfig) -> Void
    let create: (PlanQuadrantPage, PlanQuadrant, Date?) -> Void
    let row: (PlanQuadrantPage, PlanQuadrantProjection.Row, PlanQuadrant?, PlannerLaneIndex?) -> AnyView
    let move: (PlanQuadrantPage, PlanDragPayload, PlanQuadrant?) -> Bool
    let createdID: UUID?
    let checkCreated: (UUID, Bool) -> Void
    @Bindable var session: PlannerBoardSession
    let rules: ActionRules
    let dateChanged: () -> Void
    @Environment(\.inlineTask) private var inline
    @UIState private var loaded: PlanQuadrantPage?
    @AppStorage(PlannerDisplayPolicy.quadrantSortKey) private var sortRaw = TaskBoardSortPreset.manual.rawValue
    @UIState private var loadReadout = PlannerCapacityReadout.hidden
    @UIState private var problem: String?
    @UIState private var lanes: LaneResult?
    @UIState private var laneRevision = UUID()
    @UIState private var targetMissing = false

    private struct LaneInput: Equatable, Sendable {
        let request: PlanRequest
        let rules: ActionRules
        let revision: UUID
        let home: URL
    }
    private struct LaneResult: Identifiable, Sendable {
        let id = UUID()
        let input: LaneInput
        let index: PlannerLaneIndex?
    }
    private var laneInput: LaneInput? {
        guard config != nil else { return nil }
        return LaneInput(request: request, rules: rules, revision: laneRevision, home: store.reportHome)
    }
    private var currentLanes: LaneResult? { lanes?.input == laneInput ? lanes : nil }

    private var config: PlanQuadrantConfig? {
        session.quadrants.configuration(over: store.preferences.quadrantConfig)
    }

    private var input: PlanQuadrantPage.Input {
        .init(request: request, config: config, query: session.quadrants.query,
              railQuery: session.quadrants.railQuery, pending: requiresRefresh, period: session.quadrants.period,
              sort: TaskBoardSortPreset.resolve(sortRaw))
    }

    var body: some View {
        let key = laneInput
        return VStack(spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.interval) {
                PlanChoiceSearch(text: $session.quadrants.query, prompt: ProjectHeadingUI.quadrantSearch).frame(maxWidth: UI.railWidth)
                if config?.showUnassignedRail == true {
                    PlanChoiceSearch(text: $session.quadrants.railQuery, prompt: "搜索未分级").frame(maxWidth: UI.choiceWidth)
                }
                if let page = loaded, page.input == input {
                    if let label = page.selectedLabel {
                        Button(action: clearSelection) {
                            Label(label, systemImage: "xmark.circle.fill").lineLimit(1)
                        }.buttonStyle(.plain).foregroundStyle(Ink.accent).help(label + " · 清除筛选")
                    }
                    Spacer(minLength: .zero)
                    if page.input.config != nil {
                        loadReadout.indicator
                        options(page)
                    }
                    Button { settings(page, false) } label: {
                        Image(systemName: "slider.horizontal.3")
                    }.disabled(entering).help(UI.settings).accessibilityLabel(UI.settings)
                } else { Spacer() }
            }
            if let page = loaded, page.input == input {
                if page.input.config == nil { onboarding(page) }
                else {
                    HStack(spacing: MistLayout.gap) {
                        QuadrantPeriodBar(period: $session.quadrants.period, horizon: preference(\.horizon, page),
                                          today: request.today,
                                          horizonChanged: { persistHorizon(page, $0) })
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if session.previousQuadrants != nil {
                            Button(PlannerCardUI.restoreFilter) {
                                targetMissing = false
                                session.restoreQuadrants()
                                session.refreshDates(now: .now, zone: .current)
                            }.fixedSize()
                        }
                    }.disabled(preparing)
                    if let problem {
                        Text(problem).font(.caption).foregroundStyle(Ink.secondary)
                    } else if targetMissing {
                        Text(PlannerCardUI.unavailable).font(.caption).foregroundStyle(Ink.secondary)
                    } else if let currentLanes, currentLanes.index == nil {
                        Text(PlannerCardUI.boardMissing).font(.caption).foregroundStyle(Ink.secondary)
                    }
                    board(page)
                }
            } else if let problem {
                BlankState(symbol: "exclamationmark.circle", title: "无法显示四象限", detail: problem)
                if !request.filter.selected.isEmpty { Button("清除筛选", action: clearSelection) }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .padding(.horizontal, PlannerLayout.margin)
        .padding(.vertical, MistLayout.interval)
        .background(Ink.wash)
        .task(id: input) { await load(input) }
        .task(id: key) { await updateLanes(key) }
        .task(id: currentLanes?.id) { await observeLanes(currentLanes) }
        .onChange(of: settingsRevision) { _, _ in resetDisplay() }
        .onChange(of: store.preferences.quadrantConfig) { previous, current in
            handleSavedConfigChange(from: previous, to: current)
        }
        .onChange(of: entering) { _, current in
            if current, let insertion {
                session.quadrants.selected = insertion
                session.quadrants.railOpen = false
            }
        }
        .onChange(of: createdID) { _, id in
            if id != nil, let loaded, loaded.input == input { locate(in: loaded) }
        }
    }

    private var hasTemporaryDisplay: Bool {
        config != store.preferences.quadrantConfig
    }

    private func isHorizonOnlyChange(from previous: PlanQuadrantConfig, to current: PlanQuadrantConfig) -> Bool {
        guard previous.horizon != current.horizon else { return false }
        var expected = previous
        expected.horizon = current.horizon
        return expected == current
    }

    private func handleSavedConfigChange(from previous: PlanQuadrantConfig?, to current: PlanQuadrantConfig?) {
        if let previous, let current, isHorizonOnlyChange(from: previous, to: current),
           var display = session.quadrants.display,
           display.tagIDs == current.tagIDs, display.parentTagID == current.parentTagID {
            display.horizon = current.horizon
            session.quadrants.display = display == current ? nil : display
            problem = nil
            PlanWorkflow.log.debug("Quadrant horizon saved while keeping temporary display")
            return
        }
        resetDisplay()
    }

    private func resetDisplay() {
        // A saved configuration supersedes any temporary drill-down, including
        // the suspended display. Its tag bindings must never be restored later.
        session.restoreQuadrants()
        session.quadrants.display = nil
        session.quadrants.period = nil
        session.quadrants.railQuery = ""
        session.quadrants.railOpen = false
        session.quadrants.target = nil
        targetMissing = false
        problem = nil
    }

    private func canSaveDisplay(_ page: PlanQuadrantPage) -> Bool {
        inline == nil && !entering && !preparing && loaded?.input == input && page.input == input
            && store.generation == page.input.request.version && hasTemporaryDisplay
    }

    private func canRestoreDisplay(_ page: PlanQuadrantPage) -> Bool {
        inline == nil && !entering && !preparing && loaded?.input == input && page.input == input
            && hasTemporaryDisplay
    }

    private func saveDisplayDefault(_ page: PlanQuadrantPage) {
        guard canSaveDisplay(page), let next = config else {
            PlanWorkflow.log.debug("Quadrant display default save skipped")
            return
        }
        do {
            try next.validate()
        } catch {
            problem = error.localizedDescription
            PlanWorkflow.log.error("Quadrant display default validation failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        problem = nil
        PlanWorkflow.log.info("Saving quadrant display defaults, group=\(next.groupMode.rawValue, privacy: .public), completed=\(next.showCompleted), hideUnavailable=\(next.hideUnavailable), rail=\(next.showUnassignedRail)")
        save(page, next)
    }

    private func restoreDisplayDefault(_ page: PlanQuadrantPage) {
        guard canRestoreDisplay(page) else { return }
        session.quadrants.display = nil
        session.quadrants.period = nil
        if store.preferences.quadrantConfig?.showUnassignedRail != true {
            session.quadrants.railQuery = ""
            session.quadrants.railOpen = false
        }
        problem = nil
        PlanWorkflow.log.info("Restored quadrant display to saved defaults")
    }

    private func persistHorizon(_ page: PlanQuadrantPage, _ horizon: PlanQuadrantHorizon) {
        guard inline == nil, !entering, !preparing, loaded?.input == input, page.input == input,
              store.generation == page.input.request.version,
              var saved = store.preferences.quadrantConfig,
              saved.horizon != horizon else { return }
        saved.horizon = horizon
        do {
            try saved.validate()
        } catch {
            problem = error.localizedDescription
            PlanWorkflow.log.error("Quadrant horizon validation failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        problem = nil
        save(page, saved)
    }

    /// Column positions and availability span the whole work scope. Searching,
    /// changing the date or collapsing a group never rebuilds that scope.
    private func updateLanes(_ key: LaneInput?) async {
        guard let key else { lanes = nil; return }
        let request = key.request
        guard request.version == store.generation else { return }
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = request.omniEnabled ? store.catalog : nil
        let derivedCache = store.derivedCache
        let archive = TaskBoardArchive(home: key.home)
        while !Task.isCancelled, laneInput == key, request.version == store.generation {
            let now = Date()
            guard request.zone == TimeZone.current, request.today == PlanPolicy.calendar.startOfDay(for: now) else {
                dateChanged()
                return
            }
            let job = Task.detached(priority: .utility) {
                let derived = try await derivedCache.snapshot(
                    items: items, catalog: catalog, preferences: preferences, dependencies: dependencies,
                    generation: request.version, enabled: request.omniEnabled, now: now,
                    zone: request.zone, surface: .lanes
                )
                let scope = try TaskBoardScope(items: items, catalog: catalog, version: request.version,
                    enabled: request.omniEnabled, preferences: preferences, dependencies: dependencies,
                    rules: key.rules, filter: request.filter, now: now, derivedSnapshot: derived)
                try Task.checkCancellation()
                return try PlannerLaneIndex(archive: archive, scope: scope, catalog: catalog, items: items)
            }
            let result: PlannerLaneIndex?
            do {
                result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                onCancel: { job.cancel() })
            } catch is CancellationError { return }
            catch {
                PlanWorkflow.log.error("Quadrant board index unavailable")
                result = nil
            }
            guard !Task.isCancelled, laneInput == key else { return }
            lanes = LaneResult(input: key, index: result)
            let heartbeat = now.addingTimeInterval(ActionRules.Limits.tick)
            let midnight = PlanPolicy.calendar.dateInterval(of: .day, for: now)?.end
            let next = min(heartbeat, result?.scope.nextChange ?? heartbeat, midnight ?? heartbeat)
            let delay = max(PlannerCardUI.minimumRefresh, next.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
        }
    }

    private func observeLanes(_ captured: LaneResult?) async {
        guard let captured, let index = captured.index else { return }
        let archive = TaskBoardArchive(home: captured.input.home)
        do {
            try await LocalArchiveFile<TaskBoardPolicy>.monitor(home: archive.home,
                allowMissing: index.snapshot.state.revision == nil) { try archive.check(index.snapshot) }
        } catch {
            guard !Task.isCancelled, currentLanes?.id == captured.id else { return }
            // A failed observer is retried on the next normal tick. Only a
            // changed baseline should trigger another immediate disk read.
            do { try archive.check(index.snapshot) }
            catch { laneRevision = UUID() }
        }
    }

    private func locate(in page: PlanQuadrantPage) {
        guard let expected = session.quadrants.target, createdID == nil || createdID == expected.id else { return }
        let id = expected.id, grade = page.grades[id]
        let visible = page.rows[id].map(expected.matches) == true && (grade != nil || page.config.showUnassignedRail)
        if session.quadrants.positions.values.contains(where: { $0.revealed == expected }) {
            // A filter change may hide the row temporarily. A different
            // execution under the same ID must never inherit its scroll target.
            if let row = page.rows[id], !expected.matches(row) {
                session.quadrants.target = nil
                session.quadrants.positions = session.quadrants.positions.mapValues { value in
                    var position = value
                    if position.top == id { position.top = nil }
                    if position.revealed == expected { position.revealed = nil }
                    return position
                }
            }
        } else if visible {
            if let grade { session.quadrants.selected = grade }
            session.quadrants.railOpen = grade == nil
            let card = grade.flatMap { page.cards[$0] } ?? page.rail
            var position = session.quadrants.positions[grade] ?? .init()
            position.reveal(id, in: card)
            position.revealed = expected
            session.quadrants.positions[grade] = position
            targetMissing = false
        } else {
            session.quadrants.target = nil
            targetMissing = createdID == nil
        }
        if createdID == id { checkCreated(id, visible) }
    }

    private func load(_ key: PlanQuadrantPage.Input) async {
        guard key.request.version == store.generation else { return }
        problem = nil
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = key.request.omniEnabled ? store.catalog : nil
        let derivedCache = store.derivedCache
        do {
            if key.query != loaded?.input.query || key.railQuery != loaded?.input.railQuery {
                if loaded != nil { try await Task.sleep(for: UI.settle) }
            }
            try Task.checkCancellation()
            let previous = loaded
            let job = Task.detached(priority: .userInitiated) {
                let derived = try await derivedCache.snapshot(
                    items: items, catalog: catalog, preferences: preferences, dependencies: dependencies,
                    generation: key.request.version, enabled: key.request.omniEnabled, now: .now,
                    zone: key.request.zone, surface: .quadrants
                )
                return try PlanQuadrantPage(input: key, items: items, preferences: preferences, catalog: catalog,
                                            dependencies: dependencies, pending: key.pending, previous: previous,
                                            derivedSnapshot: derived)
            }
            let page = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, key == input else { return }
            loaded = page
            loadReadout = .hidden
            locate(in: page)
            PlanWorkflow.log.debug("Quadrants projected, visible=\(page.rows.count), unassigned=\(page.rail.count)")
            let readout = await PlannerCapacityReadout.background {
                guard let config = key.config else { return nil }
                let interval = try PlannerVisibleCapacity.interval(period: key.period, horizon: config.horizon,
                                                                   today: key.request.today)
                let visible = page.rows.values.filter { config.showUnassignedRail || page.grades[$0.id] != nil }
                return try PlannerVisibleCapacity.load(interval: interval, visible: visible, allItems: items,
                    catalog: catalog, dependencies: dependencies, settings: preferences.effectiveCapacity,
                    calendarEnabled: key.request.calendarEnabled)
            }
            guard !Task.isCancelled, key == input, loaded?.input == key else { return }
            loadReadout = readout
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, key == input else { return }
            problem = error.localizedDescription
        }
    }

    private func onboarding(_ page: PlanQuadrantPage) -> some View {
        ScrollView {
            VStack(spacing: PlannerLayout.gap) {
                Image(systemName: UI.icon).font(.largeTitle).foregroundStyle(Ink.accent)
                Text("选择四象限标签").font(.title2.weight(.semibold))
                Text(PlanQuadrantUI.onboarding).foregroundStyle(Ink.secondary)
                if let candidate = page.directory.suggestions.first {
                    let parent = candidate.parentTagID.flatMap { page.directory.byID[$0]?.fullName }
                    let exclusive = candidate.parentTagID.map(page.directory.exclusive.contains) ?? false
                    VStack(alignment: .leading, spacing: MistLayout.gap) {
                        Text((exclusive ? "已发现互斥组 · " : "推荐绑定 · ") + (parent ?? "现有标签"))
                            .font(.headline)
                        ForEach(PlanQuadrant.allCases) { q in
                            HStack {
                                Text(q.numeral + "  " + q.title).foregroundStyle(q.tint)
                                Spacer()
                                Text(candidate.tagIDs[q].flatMap { page.directory.byID[$0]?.name } ?? "未绑定")
                                    .lineLimit(1)
                            }
                        }
                    }.padding().background(Ink.sheet, in: RoundedRectangle(cornerRadius: MistLayout.sidebarRadius))
                    Button("确认绑定") {
                        var initial = candidate
                        initial.horizon = PlanQuadrantConfig.newSetupHorizon
                        save(page, initial)
                    }.themedPrimary()
                }
                HStack {
                    Button(UI.local) {
                        var initial = page.directory.defaults
                        initial.horizon = PlanQuadrantConfig.newSetupHorizon
                        save(page, initial)
                    }
                    Button("手动选择或调整…") { settings(page, false) }
                }
                if canBuildGroup { Button(UI.newGroup) { settings(page, true) } }
                else if request.omniEnabled { Text("完整刷新 OmniFocus 后可补建标签组。").foregroundStyle(Ink.secondary) }
            }.frame(maxWidth: UI.sheet).padding().frame(maxWidth: .infinity)
        }
    }

    private func preference<T>(_ path: WritableKeyPath<PlanQuadrantConfig, T>, _ page: PlanQuadrantPage) -> Binding<T> {
        Binding(get: { page.config[keyPath: path] }, set: { value in
            guard store.generation == page.input.request.version,
                  let saved = store.preferences.quadrantConfig,
                  var next = config else { return }
            next[keyPath: path] = value
            session.quadrants.display = next == saved ? nil : next
            problem = nil
        })
    }

    @ViewBuilder private func options(_ page: PlanQuadrantPage) -> some View {
        Button {
            let show = preference(\.showUnassignedRail, page)
            if show.wrappedValue { session.quadrants.railQuery = "" }
            session.quadrants.railOpen = !show.wrappedValue
            show.wrappedValue.toggle()
        } label: {
            Label(UI.unassigned + " \(page.rail.count)", systemImage: "sidebar.right")
                .foregroundStyle(page.config.showUnassignedRail ? Ink.accent : Ink.secondary)
        }.buttonStyle(.plain).fixedSize()
        Menu {
            Picker("分组方式", selection: preference(\.groupMode, page)) {
                ForEach(PlanQuadrantGroupMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Menu(TaskBoardUI.sortTitle) { PlannerSortChoices(raw: $sortRaw) }.disabled(entering)
            Toggle("显示已完成", isOn: preference(\.showCompleted, page))
            Toggle("隐藏不可用任务", isOn: preference(\.hideUnavailable, page))
            Divider()
            Button(PlanQuadrantCard.Labels.saveDisplay) { saveDisplayDefault(page) }
                .disabled(!canSaveDisplay(page))
            Button(PlanQuadrantCard.Labels.restoreDisplay) { restoreDisplayDefault(page) }
                .disabled(!canRestoreDisplay(page))
            Divider()
            Button(UI.settings) { settings(page, false) }.disabled(entering)
        } label: {
            Label(PlanQuadrantCard.Labels.display,
                  systemImage: hasTemporaryDisplay ? "ellipsis.circle.fill" : "ellipsis.circle")
        }.fixedSize().help(PlanQuadrantCard.Labels.display)
    }

    private func board(_ page: PlanQuadrantPage) -> some View {
        let selected = session.quadrants.selected
        let railOpen = session.quadrants.railOpen
        return GeometryReader { area in
            let compact = area.size.width < UI.width || area.size.height < UI.height
            let showRail = page.config.showUnassignedRail
            let separate = showRail && area.size.width >= UI.width + UI.railWidth && !compact
            VStack(spacing: MistLayout.interval) {
                if let inline {
                    InlineTaskRow(inline, compact: area.size.width < UI.width)
                        .id(inline.entry.id)
                        .padding(.horizontal, PlannerLayout.gap)
                        .padding(.vertical, MistLayout.gap)
                        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: MistLayout.sidebarRadius))
                        .overlay {
                            RoundedRectangle(cornerRadius: MistLayout.sidebarRadius)
                                .strokeBorder(Ink.accent.opacity(UI.draftBorderOpacity), lineWidth: MistLayout.rim)
                        }
                }
                if compact || showRail && !separate {
                    HStack {
                        if compact {
                            Picker(UI.title, selection: Binding(get: { selected }, set: {
                                session.quadrants.selected = $0
                                session.quadrants.railOpen = false
                            })) {
                                ForEach(PlanQuadrant.allCases) { q in Text(q.numeral).tag(q).help(q.title) }
                            }.labelsHidden().pickerStyle(.segmented)
                        }
                        if showRail {
                            Button(railOpen ? "返回四象限" : "查看未分级") { session.quadrants.railOpen.toggle() }
                        }
                    }.disabled(preparing)
                }
                HStack(spacing: PlannerLayout.gap) {
                    if showRail && !separate && railOpen {
                        unassigned(page)
                    } else if compact {
                        card(page, selected).id(selected)
                    } else {
                        VStack(spacing: PlannerLayout.gap) {
                            HStack(spacing: PlannerLayout.gap) { card(page, .q1); card(page, .q2) }
                            HStack(spacing: PlannerLayout.gap) { card(page, .q3); card(page, .q4) }
                        }
                        if separate { unassigned(page).frame(width: UI.railWidth) }
                    }
                }
            }
        }
    }

    private func unassigned(_ page: PlanQuadrantPage) -> some View {
        VStack(spacing: MistLayout.gap) {
            card(page, nil)
        }
    }

    @ViewBuilder private func card(_ page: PlanQuadrantPage, _ q: PlanQuadrant?) -> some View {
        let data = q.flatMap { page.cards[$0] } ?? page.rail
        let id = q.flatMap { page.config.tagIDs[$0] }
        let issue = q == nil ? nil : page.directory.issue(id)
        let requiresRemote = request.filter.source == .omniFocus || request.filter.customer?.sources == .omni
        let remoteOK = !requiresRemote || (!requiresRefresh && id.map(page.directory.remote.contains) == true)
        let day = page.input.period?.focus ?? page.input.request.today
        let index = currentLanes?.index
        let horizon = page.config.horizon
        let target = session.quadrants.target
        PlanQuadrantCard(quadrant: q, sections: data.sections, count: data.count, issue: issue,
            canCreate: q != nil && !entering && request.filter.source != .markdown && remoteOK,
            showInline: false, create: { if let q, input == page.input { create(page, q, nil) } },
            configure: { if !entering { settings(page, false) } },
            drop: { payload in input == page.input && move(page, payload, q) },
            taskRow: { row(page, $0, q, index) }, position: Binding(
                get: { session.quadrants.positions[q] ?? .init() },
                set: { position in
                    guard input == page.input, target == session.quadrants.target,
                          session.quadrants.positions[q] != position else { return }
                    session.quadrants.positions[q] = position
                }
            ), dateFiltered: page.input.period != nil || (horizon != .allActive && horizon != .noDate),
            undatedOnly: page.input.period == nil && horizon == .noDate,
            createDated: { if let q, input == page.input { create(page, q, day) } },
            dateTitle: PlanQuadrantCard.Labels.schedule(day, today: page.input.request.today))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
