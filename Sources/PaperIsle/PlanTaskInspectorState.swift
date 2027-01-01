import Combine
import Foundation
import IsleCore
import OSLog

/// Only rescan when a scheduled interval changes. Keystrokes in notes and
/// titles must not invalidate the overlap preview or create a second task.
struct InspectorTimeChange: Equatable, Sendable {
    let day: Date
    let clock: PlanClock
    let minutes: Int?
    let version: UUID
    let omniEnabled: Bool
    let zone = TimeZone.current

    init?(original: PlanItem, proposed: PlanItem, version: UUID, omniEnabled: Bool, settings: PlanCapacitySettings) {
        guard original.scheduleParts == nil, proposed.scheduleParts == nil,
              original.id == proposed.id, proposed.isUnfinished, let day = proposed.planned,
              let clock = proposed.plannedClock, proposed.planned != original.planned ||
              proposed.plannedClock != original.plannedClock || proposed.estimatedMinutes != original.estimatedMinutes
        else { return nil }
        self.day = day
        self.clock = clock
        self.version = version
        self.omniEnabled = omniEnabled
        minutes = proposed.origin == .omniFocus ? nil : (proposed.estimatedMinutes ?? settings.defaultBlockMinutes)
    }

    func proposal(_ original: PlanItem) -> DayTimelineTimeProposal {
        DayTimelineTimeProposal(item: original, targetDay: day, targetClock: clock,
                                targetEstimatedMinutes: minutes, version: version)
    }
}

/// A draft belongs to one opening of one occurrence. Old bindings must not
/// edit another task after the user changes rows or a repeating task advances.
@MainActor
final class PlanTaskInspectorDraft: ObservableObject, Identifiable {
    struct Directory: Equatable {
        let version: UUID
        let omniEnabled: Bool

        @MainActor init(_ model: Workspace) {
            version = model.plans.generation
            omniEnabled = model.omniEnabled
        }
    }

    let id = UUID()
    let original: PlanItem
    private let version: UUID
    @Published var form: PlanForm {
        didSet {
            if oldValue.hasChanges(since: original) != dirty { onChange?(dirty) }
        }
    }
    @Published var picked = [EntryKey: CustomerWorkbenchDocuments.Revision]()
    @Published private(set) var directory: Directory?
    @Published private(set) var family = false
    fileprivate var onChange: ((Bool) -> Void)?

    init(_ item: PlanItem, version: UUID) {
        original = item
        self.version = version
        form = PlanForm(item, choices: [])
    }

    var dirty: Bool { form.hasChanges(since: original) }
    var needsReason: Bool { form.requiresMoveReason(since: original) }
    var changedProject: Bool {
        form.project != (original.project?.fullName ?? "") || form.item.project != original.project
    }
    // Multiple changes can share a timestamp. The archive appends moves in order.
    var historyPositions: ReversedCollection<Range<Int>> { form.item.moves.indices.reversed() }

    func restoreProject() {
        form.item.project = original.project
        form.project = original.project?.fullName ?? ""
    }

    func setDay(_ date: Date?) {
        guard original.scheduleParts == nil else { return }
        form.item.planned = date.map(PlanPolicy.calendar.startOfDay)
        if date == nil {
            form.item.plannedClock = nil
            form.item.schedulePinned = nil
        }
        if !needsReason { form.reason = "" }
    }

    func current(in store: PlanStore) -> PlanItem? {
        if version == store.generation { return original }
        return store.items.first { $0.id == original.id && $0.reviewIdentity == original.reviewIdentity }
    }

    /// Sorting all projects and tags can dominate opening the inspector on
    /// large libraries. Only install choices, preserving edits made meanwhile.
    func loadDirectory(_ request: Directory, model: Workspace) async {
        guard original.origin != .omniFocus, directory != request else { return }
        let items = model.plans.items
        let tags = request.omniEnabled ? model.plans.catalog?.tags ?? [] : []
        let worker = Task.detached(priority: .userInitiated) { [original] in
            let hasFamily = original.origin == .local && (original.localParentID != nil ||
                items.contains { $0.localParentID == original.id })
            return (PlanForm(original, choices: items, catalogTags: tags), hasFamily)
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value },
                                                       onCancel: { worker.cancel() })
        guard !Task.isCancelled, request == Directory(model), current(in: model.plans) == original else { return }
        var ready = result.0
        ready.item = form.item
        ready.project = form.project
        ready.tags = form.tags
        ready.reason = form.reason
        form = ready
        family = result.1
        directory = request
    }

    fileprivate func validate(in model: Workspace) throws {
        guard current(in: model.plans) == original, form.item.id == original.id else {
            throw PlanArchivePolicy.stale
        }
        if needsReason && form.reason.clean.isEmpty { throw PlanArchivePolicy.reason }
        if changedProject || !form.tags.isEmpty || form.item.tags != original.tags {
            guard directory == Directory(model) else { throw PlanArchivePolicy.stale }
            if changedProject && family { throw LocalTaskTree.Rule.project }
        }
    }
}

@MainActor
final class PlanTaskInspectorState: ObservableObject {
    // Keep the sheet above the replaceable fields. A store update cannot
    // invalidate its presenter while the user is still checking a change.
    enum ChildEditor: Identifiable {
        case workLog(WorkLogRequest)
        case progress(PlanProgressRequest)
        case parts(PlanPartsEditorDraft, UUID?)

        var id: UUID {
            switch self {
            case .workLog(let request): request.id
            case .progress(let request): request.id
            case .parts(let draft, _): draft.id
            }
        }

        var original: PlanItem {
            switch self {
            case .workLog(let request): request.original
            case .progress(let request): request.item
            case .parts(let draft, _): draft.original
            }
        }
    }

    struct Change: Identifiable {
        let id = UUID()
        let draftID: UUID
        let destination: PlanItem?
    }

    @Published private(set) var draft: PlanTaskInspectorDraft?
    @Published private(set) var dirty = false
    @Published private(set) var pending: Change?
    @Published private(set) var child: ChildEditor?
    var protectsInput: Bool { dirty || child != nil }
    var item: PlanItem? { draft?.original }

    func present(_ editor: ChildEditor) {
        guard !protectsInput, pending == nil, editor.original == item else { return }
        child = editor
    }

    func dismissChild(_ id: UUID, model: Workspace) {
        guard child?.id == id else { return }
        child = nil
        refresh(model: model)
    }

    func open(_ item: PlanItem, model: Workspace) {
        guard child == nil, pending == nil, let live = model.plans.items.first(where: {
            $0.id == item.id && $0.reviewIdentity == item.reviewIdentity
        }) else {
            PlanWorkflow.log.notice("Ignored unavailable task inspector target")
            return
        }
        guard live != self.item else { return }
        if dirty, let draft {
            pending = Change(draftID: draft.id, destination: live)
        } else {
            select(live, model: model)
        }
    }

    func close() {
        guard child == nil, pending == nil else { return }
        if dirty, let draft {
            pending = Change(draftID: draft.id, destination: nil)
        } else {
            reset()
        }
    }

    func cancel(_ change: Change) {
        if pending?.id == change.id { pending = nil }
    }

    func discard(_ change: Change, model: Workspace) {
        guard change.draftID == draft?.id, pending?.id == change.id else { return }
        pending = nil
        guard let target = change.destination else { reset(); return }
        // If the destination disappeared while the alert was up, keep the
        // user's input instead of switching to an unrelated occurrence.
        guard let live = model.plans.items.first(where: {
            $0.id == target.id && $0.reviewIdentity == target.reviewIdentity
        }) else { return }
        select(live, model: model)
    }

    func reset() {
        guard child == nil else { return }
        draft?.onChange = nil
        pending = nil
        draft = nil
        dirty = false
    }

    func refresh(model: Workspace) {
        guard child == nil, let draft, !draft.dirty, pending == nil else { return }
        guard let live = draft.current(in: model.plans) else { reset(); return }
        if live != draft.original { select(live, model: model) }
    }

    private func validate(_ editing: PlanTaskInspectorDraft, model: Workspace) throws {
        guard child == nil, editing === draft, pending == nil, editing.dirty else { throw PlanArchivePolicy.stale }
        try editing.validate(in: model)
    }

    func save(_ editing: PlanTaskInspectorDraft, model: Workspace) throws -> PlanItem {
        do {
            try validate(editing, model: model)
            let saved = try editing.form.persist(in: model, replacing: editing.original, picked: editing.picked)
            if editing === draft { reset() }
            PlanWorkflow.log.info("Saved task from inspector")
            return saved
        } catch {
            PlanWorkflow.log.notice("Task inspector save rejected, draft retained")
            throw error
        }
    }

    func saveFromUI(_ editing: PlanTaskInspectorDraft, submission: PlanForm.Submission,
                    model: Workspace, verifyBeforeCommit: @MainActor () throws -> Void) async throws -> PlanItem {
        @MainActor func validateDraft() throws {
            try validate(editing, model: model)
            guard submission.matches(editing.form, picked: editing.picked) else { throw PlanArchivePolicy.stale }
        }
        do {
            try validateDraft()
            let saved = try await submission.persist(in: model, replacing: editing.original) {
                try verifyBeforeCommit()
                try validateDraft()
            }
            if editing === draft, pending == nil, child == nil, submission.matches(editing.form, picked: editing.picked) {
                reset()
            }
            PlanWorkflow.log.info("Saved task from inspector")
            return saved
        } catch {
            PlanWorkflow.log.notice("Task inspector save rejected, draft retained")
            throw error
        }
    }

    private func select(_ item: PlanItem, model: Workspace) {
        draft?.onChange = nil
        let next = PlanTaskInspectorDraft(item, version: model.plans.generation)
        next.onChange = { [weak self] changed in self?.dirty = changed }
        draft = next
        dirty = false
    }
}
