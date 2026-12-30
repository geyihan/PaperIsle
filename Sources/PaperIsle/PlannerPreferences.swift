import SwiftUI
import IsleCore

enum PlannerSettingsRoute: String, CaseIterable, Identifiable, Sendable {
    case capacity = "每日容量与可用时段"
    case tags = "标签显示"
    case quadrants = "四象限"
    var id: Self { self }
    static let title = "日程与视图"
    static let actions = "聚焦与检查"
    static let edit = "设置…"
    static let groupHint = "在此配置本机绑定。新建 OmniFocus 标签组请前往计划中心的四象限视图。"
    static let preparing = "正在核对计划范围…"

    var hint: String {
        switch self {
        case .capacity: "设置每日工作时段和任务上限，可按星期调整。"
        case .tags: "选择要置顶、隐藏或折叠的标签。"
        case .quadrants: "选择各象限对应的标签和任务显示方式。"
        }
    }

    /// Work from the same validated, scoped input as the planner. No automation
    /// or calendar requests are triggered by browsing the settings directory.
    enum Editor: Sendable {
        case capacity
        case tags(PlanTagTree)
        case quadrants(PlanQuadrantPage.Input, PlanQuadrantDirectory, PlanQuadrantRulePreviewContext)
    }

    struct Snapshot: Identifiable, Sendable {
        let id: UUID
        let omniEnabled: Bool
        let editor: Editor

        @MainActor func check(_ model: Workspace) throws {
            guard model.canShowPreferences, model.omniEnabled == omniEnabled else {
                throw PlanArchivePolicy.stale
            }
            try model.plans.checkRevision(id)
        }
    }

    @MainActor func prepare(_ model: Workspace) async throws -> Snapshot {
        guard model.canShowPreferences else { throw PlanArchivePolicy.stale }
        let store = model.plans
        store.reload()
        guard store.issue == nil else { throw PlanArchivePolicy.stale }
        let prefs = store.preferences, items = store.items, dependencies = store.dependencies
        let enabled = model.omniEnabled
        let catalog = enabled ? store.catalog : nil
        let version = store.generation
        let request = PlanRequest(version: version, restricted: prefs.workScope.active,
                                  filter: PlanFilter(), omniEnabled: enabled,
                                  projectDisplay: model.appearance.projectDisplay,
                                  calendarEnabled: false, calendarRevision: version,
                                  zone: .current, today: PlanPolicy.calendar.startOfDay(for: .now),
                                  timeline: false, backlog: .unscheduled)
        let job = Task.detached(priority: .userInitiated) { () throws -> Editor in
            try Task.checkCancellation()
            switch self {
            case .capacity: return .capacity
            case .tags:
                let work = try prefs.workScope.resolve(catalog: catalog)
                guard !work.unavailable else { throw PlanWorkScope.unavailable }
                let available = enabled ? items : items.filter { $0.origin != .omniFocus }
                return .tags(try PlanTagTree.scoped(available, catalog: catalog, customer: nil, work: work))
            case .quadrants:
                let input = PlanQuadrantPage.Input(request: request, config: prefs.quadrantConfig, query: "", railQuery: "")
                guard try !prefs.workScope.resolve(catalog: catalog).unavailable else { throw PlanWorkScope.unavailable }
                let directory = try PlanQuadrantDirectory(items: items, preferences: prefs, catalog: catalog,
                                                            filter: request.filter)
                let preview = PlanQuadrantRulePreviewContext(items: items, preferences: prefs, catalog: catalog,
                    dependencies: dependencies, filter: request.filter, query: input.query, today: request.today,
                    omniEnabled: request.omniEnabled, projectDisplay: request.projectDisplay, period: input.period)
                return .quadrants(input, directory, preview)
            }
        }
        let editor = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        try Task.checkCancellation()
        let snapshot = Snapshot(id: version, omniEnabled: enabled, editor: editor)
        try snapshot.check(model)
        return snapshot
    }
}

struct PlannerPreferences: View {
    private typealias Route = PlannerSettingsRoute
    @ObservedObject var model: Workspace
    @UIState private var pending: Route?
    @UIState private var ready: Route.Snapshot?
    @UIState private var problem: String?

    var body: some View {
        PreferencesBlock(Route.title) {
            PreferencesRow(PlannerHomeLink.settingsTitle, hint: PlannerHomeLink.settingsHint) {
                HStack(spacing: PlannerLayout.gap) { PlannerHomeOptions() }
                    .toggleStyle(.checkbox).fixedSize()
            }
            PreferencesDivider()
            PreferencesRow(PlanProjectDisplay.label) {
                Picker(PlanProjectDisplay.label, selection: $model.appearance.projectDisplay) {
                    ForEach(PlanProjectDisplay.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().fixedSize().accessibilityLabel(PlanProjectDisplay.label)
            }
            ForEach(Route.allCases) { route in
                PreferencesDivider()
                PreferencesRow(route.rawValue, hint: route.hint) {
                    Button(Route.edit) { pending = route }
                        .buttonStyle(PreferencesActionStyle()).accessibilityLabel(route.rawValue)
                }
            }
            if pending != nil { ProgressView(Route.preparing).controlSize(.small) }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .disabled(pending != nil)
        .task(id: pending) {
            guard let route = pending else { return }
            problem = nil
            defer { if pending == route { pending = nil } }
            do { ready = try await route.prepare(model) }
            catch is CancellationError {}
            catch { problem = error.localizedDescription }
        }
        .sheet(item: $ready) { snapshot in
            editor(snapshot).paperPanel(model.appearance.style)
        }
        PreferencesBlock(Route.actions) {
            HStack(spacing: PlannerLayout.gap) {
                ActionSettings(model: model, waiting: false)
                Spacer()
                Button(PreferencesPage.open) { model.openPlannerHome(.calendar) }
                    .disabled(pending != nil)
            }
            .buttonStyle(PreferencesActionStyle())
        }
    }

    @ViewBuilder private func editor(_ snapshot: Route.Snapshot) -> some View {
        let store = model.plans
        switch snapshot.editor {
        case .capacity:
            PlanCapacityPopover(store: store, version: snapshot.id) { ready = nil }
        case .tags(let tree):
            PlanTagSettings(store: store, tree: tree, version: snapshot.id)
        case .quadrants(let input, let directory, let preview):
            PlanQuadrantConfigSheet(input: input, directory: directory, previewContext: preview, save: { value in
                try snapshot.check(model)
                try store.updateQuadrantConfig(value, directory: directory, version: snapshot.id)
                ready = nil
            })
        }
    }
}
