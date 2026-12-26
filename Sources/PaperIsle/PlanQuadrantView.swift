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
    let settingsRevision: UUID
    let clearSelection: () -> Void
    let settings: (PlanQuadrantPage, Bool) -> Void
    let save: (PlanQuadrantPage, PlanQuadrantConfig) -> Void
    let create: (PlanQuadrantPage, PlanQuadrant) -> Void
    let row: (PlanQuadrantPage, PlanQuadrantProjection.Row, PlanQuadrant?) -> AnyView
    let move: (PlanQuadrantPage, PlanDragPayload, PlanQuadrant?) -> Bool
    let createdID: UUID?
    let checkCreated: (UUID, Bool) -> Void
    @Environment(\.inlineTask) private var inline
    @UIState private var loaded: PlanQuadrantPage?
    @UIState private var problem: String?
    @UIState private var query = ""
    @UIState private var railQuery = ""
    @UIState private var selected: PlanQuadrant = .q1
    @UIState private var railOpen = false
    @UIState private var display: PlanQuadrantConfig?
    @UIState private var positions = [PlanQuadrant?: PlanQuadrantCard.Position]()

    private var config: PlanQuadrantConfig? {
        guard let saved = store.preferences.quadrantConfig else { return nil }
        guard let display, saved.tagIDs == display.tagIDs, saved.parentTagID == display.parentTagID else { return saved }
        return display
    }

    private var input: PlanQuadrantPage.Input {
        .init(request: request, config: config, query: query,
              railQuery: railQuery, pending: requiresRefresh)
    }

    var body: some View {
        VStack(spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.interval) {
                PlanChoiceSearch(text: $query, prompt: "搜索任务、项目或标签").frame(maxWidth: UI.railWidth)
                if config?.showUnassignedRail == true {
                    PlanChoiceSearch(text: $railQuery, prompt: "搜索未分级").frame(maxWidth: UI.choiceWidth)
                }
                if let page = loaded, page.input == input {
                    if let label = page.selectedLabel {
                        Button(action: clearSelection) {
                            Label(label, systemImage: "xmark.circle.fill").lineLimit(1)
                        }.buttonStyle(.plain).foregroundStyle(Ink.accent).help(label + " · 清除筛选")
                    }
                    Spacer(minLength: .zero)
                    if page.input.config != nil { options(page) }
                    Button { settings(page, false) } label: {
                        Image(systemName: "slider.horizontal.3")
                    }.help(UI.settings).accessibilityLabel(UI.settings)
                } else { Spacer() }
            }.disabled(entering)
            if let page = loaded, page.input == input {
                if page.input.config == nil { onboarding(page) }
                else { board(page) }
            } else if let problem {
                BlankState(symbol: "exclamationmark.circle", title: "无法显示四象限", detail: problem)
                if !request.filter.selected.isEmpty { Button("清除筛选", action: clearSelection) }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .padding(.horizontal, PlannerLayout.margin)
        .padding(.vertical, MistLayout.interval)
        .background(Ink.wash)
        .task(id: input) { await load(input) }
        .onChange(of: settingsRevision) { _, _ in
            display = nil
            railQuery = ""
        }
        .onChange(of: entering) { _, current in
            if current, let insertion { selected = insertion; railOpen = false }
        }
    }

    private func load(_ key: PlanQuadrantPage.Input) async {
        problem = nil
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = key.request.omniEnabled ? store.catalog : nil
        do {
            if key.query != loaded?.input.query || key.railQuery != loaded?.input.railQuery {
                if loaded != nil { try await Task.sleep(for: UI.settle) }
            }
            try Task.checkCancellation()
            let previous = loaded
            let job = Task.detached(priority: .userInitiated) {
                try PlanQuadrantPage(input: key, items: items, preferences: preferences, catalog: catalog,
                                     dependencies: dependencies, pending: key.pending, previous: previous)
            }
            let page = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, key == input else { return }
            loaded = page
            if let createdID {
                let grade = page.grades[createdID]
                let visible = page.rows[createdID] != nil && (grade != nil || page.config.showUnassignedRail)
                if visible {
                    if let grade { selected = grade }
                    railOpen = grade == nil
                    let card = grade.flatMap { page.cards[$0] } ?? page.rail
                    var position = positions[grade] ?? .init()
                    position.reveal(createdID, in: card)
                    positions[grade] = position
                }
                checkCreated(createdID, visible)
            }
            PlanWorkflow.log.debug("Quadrants projected, visible=\(page.rows.count), unassigned=\(page.rail.count)")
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
                    Button("确认绑定") { save(page, candidate) }.themedPrimary()
                }
                HStack {
                    Button(UI.local) { save(page, page.directory.defaults) }
                    Button("手动选择或调整…") { settings(page, false) }
                }
                if canBuildGroup { Button(UI.newGroup) { settings(page, true) } }
                else if request.omniEnabled { Text("完整刷新 OmniFocus 后可补建标签组。").foregroundStyle(Ink.secondary) }
            }.frame(maxWidth: UI.sheet).padding().frame(maxWidth: .infinity)
        }
    }

    private func preference<T>(_ path: WritableKeyPath<PlanQuadrantConfig, T>, _ page: PlanQuadrantPage) -> Binding<T> {
        Binding(get: { page.config[keyPath: path] }, set: { value in
            var next = page.config
            next[keyPath: path] = value
            display = next
        })
    }

    @ViewBuilder private func options(_ page: PlanQuadrantPage) -> some View {
        Button {
            let show = preference(\.showUnassignedRail, page)
            if show.wrappedValue { railQuery = ""; railOpen = false }
            else { railOpen = true }
            show.wrappedValue.toggle()
        } label: {
            Label(UI.unassigned + " \(page.rail.count)", systemImage: "sidebar.right")
                .foregroundStyle(page.config.showUnassignedRail ? Ink.accent : Ink.secondary)
        }.buttonStyle(.plain).fixedSize()
        Menu {
            Picker("日期范围", selection: preference(\.horizon, page)) {
                ForEach(PlanQuadrantHorizon.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("分组方式", selection: preference(\.groupMode, page)) {
                ForEach(PlanQuadrantGroupMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Toggle("显示已完成", isOn: preference(\.showCompleted, page))
            Toggle("隐藏不可用任务", isOn: preference(\.hideUnavailable, page))
            Divider()
            Button(UI.settings) { settings(page, false) }
        } label: {
            Label(page.config.horizon.rawValue, systemImage: "ellipsis.circle")
        }.fixedSize().help("日期范围、分组和显示选项")
    }

    private func board(_ page: PlanQuadrantPage) -> some View {
        GeometryReader { area in
            let compact = area.size.width < UI.width || area.size.height < UI.height
            let showRail = page.config.showUnassignedRail
            let separate = showRail && area.size.width >= UI.width + UI.railWidth && !compact
            VStack(spacing: MistLayout.interval) {
                if let inline, insertion == nil { InlineTaskRow(inline, compact: true).id(inline.entry.id) }
                if compact || showRail && !separate {
                    HStack {
                        if compact {
                            Picker(UI.title, selection: Binding(get: { selected }, set: {
                                selected = $0
                                railOpen = false
                            })) {
                                ForEach(PlanQuadrant.allCases) { q in Text(q.numeral).tag(q).help(q.title) }
                            }.labelsHidden().pickerStyle(.segmented)
                        }
                        if showRail {
                            Button(railOpen ? "返回四象限" : "查看未分级") { railOpen.toggle() }
                        }
                    }.disabled(entering)
                }
                HStack(spacing: PlannerLayout.gap) {
                    if showRail && !separate && railOpen && !entering {
                        unassigned(page)
                    } else if compact {
                        card(page, entering ? insertion ?? selected : selected).id(entering ? insertion ?? selected : selected)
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
        PlanQuadrantCard(quadrant: q, sections: data.sections, count: data.count, issue: issue,
            canCreate: q != nil && !entering && request.filter.source != .markdown && remoteOK,
            showInline: q != nil && insertion == q, create: { if let q { create(page, q) } },
            configure: { if !entering { settings(page, false) } },
            drop: { payload in input == page.input && move(page, payload, q) },
            taskRow: { row(page, $0, q) }, position: Binding(
                get: { positions[q] ?? .init() },
                set: { positions[q] = $0 }
            ), dateFiltered: page.config.horizon != .allActive && page.config.horizon != .noDate)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
