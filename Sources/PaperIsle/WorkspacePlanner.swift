import AppKit
import Foundation
import Observation
import Combine
import OSLog

/// Window visibility is separate from the lifetime of the background reader.
/// Creating a workspace (or inspecting its refresh policy) must not load the plan archive.
@MainActor @Observable
final class WorkspacePlanner {
    var visible = false
    // Ephemeral navigation only. Neither field belongs to a library or the plan archive.
    var homeSection: PlanCenter.Section?
    var homeDraft = false
    var homeDialog = false
    @ObservationIgnored weak var hostWindow: NSWindow?
    var inspectionID: UUID?
    var editing = false
    var focusSession: FocusSessionState?
    var returnFilter: PlanFilter?

    private let home: URL
    private let read: OmniRefreshController.Read
    private let canAccess: @MainActor () -> Bool
    @ObservationIgnored private(set) lazy var actions = ActionPreferences(home: home)
    let omniWrites = OmniWriteback()
    let planWrites: PlanWriteQueue
    let windowAccess = OmniWindowAccess()
    var companionEntry: CompanionNavigation?
    var quickRequest: QuickOpenNavigation?
    @ObservationIgnored private(set) var loadedPlans: PlanStore?
    @ObservationIgnored private(set) var loadedGoals: GoalStore?
    var plans: PlanStore {
        if let loadedPlans { return loadedPlans }
        let store = PlanStore(home: home, writes: planWrites, weekClock: { .now }, weekCatalog: canAccess)
        loadedPlans = store
        return store
    }
    @ObservationIgnored private var goalsObservation: AnyCancellable?
    var goals: GoalStore {
        access(keyPath: \.goals)
        if let loadedGoals { return loadedGoals }
        let store = GoalStore(home: home, clock: { .now })
        loadedGoals = store
        goalsObservation = store.objectWillChange.sink { [weak self] in
            // GoalStore mutations are isolated to the main actor. Planning views
            // using the @Observable coordinator also observe the shared archive.
            self?.withMutation(keyPath: \.goals) {}
        }
        return store
    }
    var taskLinks: TaskLinkStore { plans.taskLinks }
    @ObservationIgnored private(set) lazy var omniRefresh = OmniRefreshController(
        checkpoint: .init(home: home), settingsHome: home, read: read
    )
    @ObservationIgnored private(set) lazy var taskTransfer = TaskTransfer(
        store: taskLinks, destination: OmniFocusBridge(),
        catalog: { [weak self] in self?.plans.catalog }, authorization: { [omniRefresh] in omniRefresh.permit },
        canAccess: canAccess
    )

    init(home: URL, read: @escaping OmniRefreshController.Read, canAccess: @escaping @MainActor () -> Bool,
         writeActivity: @escaping @MainActor () -> Void = {}) {
        self.home = home
        planWrites = PlanWriteQueue(activityChanged: writeActivity)
        self.read = read
        self.canAccess = canAccess
    }

    func foreground(applicationActive: Bool) -> Bool {
        visible && applicationActive
    }

    func blocked(panel: Panel?, inProgress: Bool) -> Bool {
        if case .taskLinks = panel { return true }
        if case .companion = panel { return true }
        if case .planner = panel, quickRequest != nil { return true }
        if case .planner(let seed, _) = panel, seed != nil, !visible { return true }
        return inProgress || editing || omniWrites.busy || planWrites.busy
    }
}

extension Workspace {
    var plannerHomeSection: PlanCenter.Section? { planner.homeSection }
    var showingPlannerHome: Bool { plannerHomeSection != nil }
    // Inspect the actual window at command time. A nested sheet may have its
    // own presentation state and still need to handle commands within it.
    var plannerHomeHasSheet: Bool { showingPlannerHome && planner.hostWindow?.attachedSheet != nil }
    var plannerHomeLocked: Bool {
        showingPlannerHome && (editingPlan || planner.homeDraft || planner.homeDialog || omniWrites.busy || planner.planWrites.busy)
    }
    var presentingPlanner: Bool {
        if case .planner = panel { return true }
        return showingPlannerHome && panel == nil
    }

    func openPlannerHome(_ section: PlanCenter.Section) {
        guard panel == nil, !inProgress, !plannerHomeLocked, canSwitchEditor,
              writingReader?.writing == nil, !omniWrites.busy else { return }
        if !showingPlannerHome {
            guard !plannerVisible, leaveEditorForBrowsing() else { return }
            selection.search.cancelAutoOpen()
            plans.reload()
            planner.inspectionID = nil
            PlanWorkflow.log.debug("Opened planner in library workspace")
        }
        planner.homeSection = section
        preferencesWindow.mainPanelOpened()
    }

    @discardableResult func closePlannerHome() -> Bool {
        guard showingPlannerHome else { return true }
        guard !plannerHomeLocked, canSwitchEditor else { return false }
        finishPlannerHome()
        return true
    }

    // A confirmed action inside a planner sheet can hand off to a document
    // even though that same sheet prevents unrelated sidebar navigation.
    func finishPlannerHome() {
        guard showingPlannerHome else { return }
        planner.homeSection = nil
        planner.homeDraft = false
        planner.homeDialog = false
        PlanWorkflow.log.debug("Left planner in library workspace")
    }

    var plans: PlanStore { planner.plans }
    var goals: GoalStore { planner.goals }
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
