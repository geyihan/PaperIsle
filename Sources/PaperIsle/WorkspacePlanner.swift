import Foundation
import Observation

/// Window visibility is separate from the lifetime of the background reader.
/// Creating a workspace (or inspecting its refresh policy) must not load the plan archive.
@MainActor @Observable
final class WorkspacePlanner {
    var visible = false
    var inspectionID: UUID?
    var editing = false
    var focusSession: FocusSessionState?
    var returnFilter: PlanFilter?

    private let home: URL
    private let read: OmniRefreshController.Read
    private let canAccess: @MainActor () -> Bool
    @ObservationIgnored private(set) lazy var actions = ActionPreferences(home: home)
    let omniWrites = OmniWriteback()
    let windowAccess = OmniWindowAccess()
    var companionEntry: CompanionNavigation?
    @ObservationIgnored private(set) lazy var plans = PlanStore(home: home, weekClock: { .now }, weekCatalog: canAccess)
    var taskLinks: TaskLinkStore { plans.taskLinks }
    @ObservationIgnored private(set) lazy var omniRefresh = OmniRefreshController(
        checkpoint: .init(home: home), settingsHome: home, read: read
    )
    @ObservationIgnored private(set) lazy var taskTransfer = TaskTransfer(
        store: taskLinks, destination: OmniFocusBridge(),
        catalog: { [weak self] in self?.plans.catalog }, authorization: { [omniRefresh] in omniRefresh.permit },
        canAccess: canAccess
    )

    init(home: URL, read: @escaping OmniRefreshController.Read, canAccess: @escaping @MainActor () -> Bool) {
        self.home = home
        self.read = read
        self.canAccess = canAccess
    }

    func foreground(applicationActive: Bool) -> Bool {
        visible && applicationActive
    }

    func blocked(panel: Panel?, inProgress: Bool) -> Bool {
        if case .taskLinks = panel { return true }
        if case .companion = panel { return true }
        if case .planner(let seed, _) = panel, seed != nil, !visible { return true }
        return inProgress || editing || omniWrites.busy
    }
}

extension Workspace {
    var plans: PlanStore { planner.plans }
    var taskLinks: TaskLinkStore { planner.taskLinks }
    var omniWrites: OmniWriteback { planner.omniWrites }
    var omniRefresh: OmniRefreshController { planner.omniRefresh }
    var taskTransfer: TaskTransfer { planner.taskTransfer }

    var plannerVisible: Bool {
        get { planner.visible }
        set {
            planner.visible = newValue
            updateOmniRefresh()
        }
    }

    var editingPlan: Bool {
        get { planner.editing }
        set {
            planner.editing = newValue
            updateOmniRefresh()
        }
    }

    var focusSession: FocusSessionState? { planner.focusSession }

    func startFocusSession(_ item: PlanItem, returnFilter: PlanFilter) {
        if let active = focusSession {
            // A second entry may narrow the same task to a customer or tag.
            // Preserve a running session only for the same effective selection.
            if active.taskID == item.id, active.reviewIdentity == item.reviewIdentity,
               active.hasFocusScope, active.returnFilter.customer == returnFilter.customer,
               active.returnFilter.source == returnFilter.source,
               active.returnFilter.selected == returnFilter.selected,
               returnFilter.selected.isEmpty || active.focusGroup == plans.preferences.group {
                active.collapsed = false
                panel = nil
                return
            }
            guard allowFocusSwitch(active) else { return }
        }
        guard let live = plans.items.first(where: {
            $0.id == item.id && !$0.missing && $0.reviewIdentity == item.reviewIdentity
        }) else { report(PlanArchivePolicy.stale); return }
        installFocus(FocusSessionState(item: live, returnFilter: returnFilter, focusGroup: plans.preferences.group))
        planner.returnFilter = returnFilter
        panel = nil
        if !live.documentKeys.isEmpty {
            try? revealPlan(live)
        }
    }

    func endFocusSession(reopenPlanner: Bool) {
        if let session = focusSession, !protectFocusDrafts(session) { return }
        let savedFilter = planner.focusSession?.returnFilter ?? planner.returnFilter
        planner.focusSession?.stop()
        planner.focusSession = nil
        if reopenPlanner {
            planner.returnFilter = savedFilter
            panel = .planner(nil)
        } else {
            planner.returnFilter = nil
        }
    }
}
