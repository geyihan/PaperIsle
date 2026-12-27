import Foundation
import IsleCore
import Observation
import os
import OSLog

/// Freeze both the focused occurrence and the exact selected child before any
/// confirmation. A redraw, changed permission or refresh cannot retarget it.
@MainActor
struct FocusChildrenAction: Identifiable {
    enum Kind { case add, toggle, open }

    let id = UUID()
    let kind: Kind
    let item: PlanItem
    let context: FocusChildrenScope
    private let focus: FocusMaterialTarget
    private let access: SOPAccess?
    private let permit: OmniAutomation.Permit?
    private let creationLinks: Data?
    private let active = OSAllocatedUnfairLock(initialState: true)

    init(_ kind: Kind, item: PlanItem, snapshot: FocusChildrenSnapshot, version: UUID,
         model: Workspace, session: FocusSessionState) throws {
        guard version == model.plans.generation, snapshot.contains(item),
              item.origin == snapshot.root.origin, item.origin != .markdown, !item.missing else {
            throw PlanArchivePolicy.stale
        }
        switch kind {
        case .add: guard snapshot.canAdd(item) else { throw PlanArchivePolicy.stale }
        case .toggle: guard snapshot.canToggle(item) else { throw PlanArchivePolicy.stale }
        case .open: break
        }
        self.kind = kind
        self.item = item
        context = snapshot.context
        focus = FocusMaterialTarget(model: model, session: session, item: snapshot.root)
        access = item.origin == .omniFocus ? SOPAccess(model, customer: context.filter.customer) : nil
        permit = item.origin == .omniFocus ? model.omniRefresh.permit : nil
        creationLinks = kind == .add ? model.taskLinks.reportDigest : nil
        try validate(model)
        if item.origin == .omniFocus, kind != .open {
            let token = active
            withObservationTracking {
                _ = model.focusSession?.id
            } onChange: {
                token.withLock { $0 = false }
            }
        }
    }

    // Cheap checks for the sheet. Revalidate disk, scope and task identity
    // separately at submission and again on the automation lane.
    func confirmationIssue(store: PlanStore, sync: OmniRefreshController, links: TaskLinkStore) -> String? {
        if item.origin == .omniFocus {
            if sync.requiresRefresh { return OmniWritePolicy.pending.message }
            if permit?.current != true { return ExtensionPreferences.unavailable.message }
        }
        if let issue = store.issue { return issue }
        if store.generation != focus.version { return PlanArchivePolicy.stale.message }
        if let creationLinks {
            if let issue = links.issue { return issue }
            if creationLinks != links.reportDigest { return TaskLinkArchivePolicy.stale.message }
        }
        return nil
    }

    private func validate(_ model: Workspace) throws {
        guard active.withLock({ $0 }), let session = model.focusSession, session.id == focus.sessionID,
              session.taskID == focus.item.id, session.reviewIdentity == focus.item.reviewIdentity,
              context == FocusChildrenScope(session: session, group: model.plans.preferences.group),
              model.panel == nil, !model.editingPlan, model.canSwitchEditor,
              model.plans.generation == focus.version, model.plans.issue == nil,
              model.plans.items.contains(focus.item), model.plans.items.contains(item) else {
            throw PlanArchivePolicy.stale
        }
        let catalog = model.omniEnabled ? model.plans.catalog : nil
        let work = try model.plans.preferences.workScope.resolve(catalog: catalog)
        let customer = try context.resolve(root: focus.item, catalog: catalog, work: work)
        guard work.includes(item), customer?.includes(item) != false else { throw PlanWorkScope.outside }
        if item.origin == .omniFocus {
            guard model.companionEnabled, permit?.current == true, let access else {
                throw ExtensionPreferences.unavailable
            }
            try access.check()
        }
        if kind != .open {
            if let issue = confirmationIssue(store: model.plans, sync: model.omniRefresh, links: model.taskLinks) {
                throw Problem(issue)
            }
            guard !model.omniWrites.busy, model.omniRefresh.reading == nil else { throw OmniWritePolicy.busy }
            try focus.validate(model)
        }
        try model.plans.checkRevision(focus.version)
    }

    func open(in model: Workspace) async throws {
        guard kind == .open else { throw PlanPolicy.invalid }
        try validate(model)
        if item.origin == .omniFocus {
            try await model.openOmni(item)
        } else {
            model.showPlans(seed: item, inspecting: true)
        }
    }

    func submit(_ raw: String, in model: Workspace) async throws -> PlanItem {
        guard kind != .open, kind == .add || raw.isEmpty else { throw PlanPolicy.invalid }
        let name = kind == .add ? try FocusChildrenSnapshot.title(raw) : nil
        try validate(model)
        let store = model.plans
        if item.origin == .local {
            let next: PlanItem
            if let name {
                var child = try LocalTaskTree(store.items).draft(nextTo: item, insertion: .child)
                child.title = name
                try child.validate()
                try store.preferences.checkEditedTags(child.tags, replacing: [],
                                                      catalog: model.omniEnabled ? store.catalog : nil)
                next = child
            } else {
                next = try PlanWorkflow.updating(item, status: item.status == .done ? .todo : .done)
            }
            try store.save(next, replacing: name == nil ? item : nil)
            PlanArchivePolicy.log.info("Focus local child saved, created=\(name != nil)")
            return store.items.first(where: { $0.id == next.id }) ?? next
        }
        guard let access else { throw ExtensionPreferences.unavailable }
        let remote = try FocusChildrenRemote(item, title: name, store: store, root: focus.item, context: context)
        let checkPlan = store.reviewRevisionCheck(), checkLinks = model.taskLinks.reviewRevisionCheck()
        let token = active
        defer { model.updateOmniRefresh() }
        // Before a mutation this rejects the queued request without a send.
        // After dispatch the same check prevents an unverified read from
        // clearing the write checkpoint in a different focus session.
        let result = try await OmniAutomation.checkingBeforeDispatch({
            try access.check()
            try checkPlan()
            try checkLinks()
            guard token.withLock({ $0 }) else { throw PlanArchivePolicy.stale }
        }) {
            try await model.omniWrites.apply(remote.draft, store: store, sync: model.omniRefresh,
                preferences: { model.extensions }, writer: remote.writer, reader: .init(),
                validateReadback: remote.verify, links: {
                    try access.check()
                    try checkLinks()
                    guard token.withLock({ $0 }) else { throw PlanArchivePolicy.stale }
                    return try model.verifiedOmniLinks()
                })
        }
        switch result {
        case .saved(let saved): return saved
        case .needsRefresh(let message): throw Problem(message)
        }
    }
}
