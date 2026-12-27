import SwiftUI
import IsleCore

/// A one-shot navigation hand-off. This never edits global visibility,
/// saved customer choices or the calendar filter of another window.
struct CompanionNavigation: Equatable {
    let request: OmniCompanionRequest
    let folder: String?
    let project: String?
    let gantt: Bool

    init(request: OmniCompanionRequest, catalog: OmniCatalog, scope: PlanWorkScope,
         gantt: Bool, visibility: GanttVisibility) throws {
        self.request = request
        self.gantt = gantt
        let work = try scope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        switch request.route.target {
        case .folder(let key):
            guard !gantt, work.allowsFolder(key), catalog.folders.contains(where: { $0.id == key }) else {
                throw OmniFolderIndex.unavailable
            }
            folder = key
            project = nil
        case .project(let key):
            guard work.allowsProject(key), catalog.projects.contains(where: { $0.id == key && $0.status != .dropped })
            else { throw OmniSafety.stale }
            guard !gantt || !visibility.hidden.contains(key) else { throw CompanionNavigation.hidden }
            project = key
            folder = nil
        default: throw OmniSafety.stale
        }
    }

    static let hidden = Problem("此项目已在甘特图中隐藏。请先在项目显示设置中恢复。")
}

struct CompanionNavigationButtons: View {
    let model: Workspace
    let request: OmniCompanionRequest
    let permit: OmniAutomation.Permit
    @AppStorage(GanttVisibility.storageKey) private var visibility = ""
    @UIState private var issue: String?

    var body: some View {
        HStack {
            switch request.route.target {
            case .folder: Button("打开客户工作台") { open(false) }
            case .project:
                Button("查看项目") { open(false) }
                    .keyboardShortcut(request.route.purpose == .workbench ? .defaultAction : nil)
                Button("定位甘特图") { open(true) }
                    .keyboardShortcut(request.route.purpose == .gantt ? .defaultAction : nil)
            default: EmptyView()
            }
        }
        if let issue { Text(issue).foregroundStyle(.orange) }
    }

    private func open(_ gantt: Bool) {
        do {
            guard request.current(in: model, permit: permit), let catalog = model.plans.catalog else {
                throw OmniSafety.stale
            }
            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
            try model.plans.checkRevision(request.version)
            try model.taskLinks.checkRevision()
            let destination = try CompanionNavigation(request: request, catalog: catalog,
                scope: model.plans.preferences.workScope, gantt: gantt,
                visibility: gantt ? GanttVisibility.decode(visibility) : .init())
            model.planner.companionEntry = destination
            model.panel = .planner(nil)
        } catch { issue = (error as? Problem)?.message ?? OmniSafety.stale.message }
    }
}

extension OmniCompanionRequest {
    static let refreshedElsewhere = "原任务已换期、已移动或无法核实。请从 OmniFocus 重新选择。"
    static let refreshFailure = "同步未完成，保留原有计划。请查看同步详情。"

    func matchesRefresh(_ prior: Selection, _ next: Selection) -> Bool {
        guard prior.paths == next.paths else { return false }
        switch route.target {
        case .tasks:
            return prior.rows.count == next.rows.count && zip(prior.rows, next.rows).allSatisfy {
                $0.task == $1.task && $0.occurrence == $1.occurrence && $0.projectID == $1.projectID && $0.project == $1.project
            }
        case .project: return prior.project == next.project
        case .folder, .perspective, .dashboard: return prior.context == next.context
        }
    }

    @MainActor func refresh(_ model: Workspace, prior: Selection?, permit: OmniAutomation.Permit) {
        do {
            guard current(in: model, permit: permit) else { throw OmniSafety.stale }
            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
            try model.plans.checkRevision(version)
            try model.taskLinks.checkRevision()
        } catch { model.notify(Self.unavailable); return }
        model.omniRefresh.refreshCompanion(release: { model.panel = nil }, success: { [weak model] in
            Task { @MainActor in
                guard let model, permit.current, model.companionEnabled else { return }
                do {
                    let next = Self(route: route, version: model.plans.generation)
                    let result = try await next.localSelection(store: model.plans, enabled: model.companionEnabled)
                    guard permit.current, model.companionEnabled, next.version == model.plans.generation,
                          prior.map({ matchesRefresh($0, result) }) ?? true else { throw OmniSafety.stale }
                    try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
                    model.inspectCompanion(route)
                } catch { model.notify(Self.refreshedElsewhere) }
            }
        }, failure: { [weak model] in model?.notify(Self.refreshFailure) })
    }

    @MainActor func enterFocus(_ row: Preview, model: Workspace, permit: OmniAutomation.Permit) throws {
        let item = try checkedItem(row, in: model, permit: permit)
        guard item.status == .todo || item.status == .doing, model.focusSession == nil else {
            throw OmniSafety.stale
        }
        model.startFocusSession(item, returnFilter: PlanFilter(scope: .day))
    }
}
