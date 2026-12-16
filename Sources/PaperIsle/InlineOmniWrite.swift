import Foundation
import IsleCore
import OSLog

/// A row is an uncommitted new task. Indentation and prefill never touch
/// OmniFocus, and a verified receipt is the only anchor for the next row.
enum InlineOmniWrite {
    private typealias Rule = OmniWritePolicy
    private static let titleField = "任务名称"

    static func prepare(_ anchor: PlanItem, kind: PlanInsertion, items: [PlanItem],
                        preferences: PlanPreferences, catalog: OmniCatalog?, version: UUID) throws -> OmniEditDraft {
        try Task.checkCancellation()
        guard let catalog, catalog.supportsWriting else { throw Rule.refresh }
        guard anchor.origin == .omniFocus, !anchor.missing, let id = anchor.remoteID else { throw Rule.unavailable }
        guard items.count < PlanPolicy.maxItems, catalog.taskIDs.count < PlanPolicy.maxRemote else {
            throw PlanArchivePolicy.full
        }
        let work = try preferences.workScope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        guard work.includes(anchor) else { throw PlanWorkScope.outside }
        let target: OmniEditTarget = kind == .child ? .child(anchor) : .sibling(anchor)
        // The draft verifies this exact anchor and resolves the real parent,
        // including parents hidden by filtering or absent from the visible day.
        var draft = try OmniEditDraft(target: target, catalog: catalog, items: items, version: version, work: work)
        try Task.checkCancellation()
        draft.values.tagIDs = anchor.tags.map(\.id)
        draft.values.planned = catalog.plannedDates?[id]
        Rule.log.debug("Prepared inline OmniFocus task, child=\(kind == .child), tags=\(draft.values.tagIDs.count)")
        return draft
    }

    /// nil means explicitly move to the project root (or inbox). Never
    /// silently replace a failed lookup of a non-nil parent with the root.
    static func moving(_ draft: OmniEditDraft, under parentID: String?) throws -> OmniEditDraft {
        try checkCreation(draft)
        guard !draft.needsProjectSelection else { throw Rule.missingProject }
        if let project = draft.values.projectID, !draft.projects.contains(where: { $0.id == project }) {
            throw Rule.invalidChoice
        }
        if let parentID, !TaskLinkPolicy.validID(parentID) { throw Rule.parent }
        var next = draft
        next.values.parentID = parentID
        try next.checkParent()
        return next
    }

    private static func checkCreation(_ draft: OmniEditDraft) throws {
        guard draft.id == nil, draft.before == nil, draft.ganttMove == nil,
              !draft.values.completed, draft.values.recurrence == nil else { throw PlanPolicy.invalid }
    }

    @MainActor static func submit(_ draft: OmniEditDraft, model: Workspace,
                                  writer: OmniTaskWriter, reader: OmniPlanReader) async throws -> OmniWriteback.Outcome {
        guard !model.inProgress else { throw Rule.busy }
        defer { model.updateOmniRefresh() }
        return try await submit(draft, store: model.plans, sync: model.omniRefresh, writes: model.omniWrites,
                                preferences: { model.extensions }, writer: writer, reader: reader)
    }

    @MainActor static func submit(_ draft: OmniEditDraft, store: PlanStore, sync: OmniRefreshController,
                                  writes: OmniWriteback, preferences: () -> ExtensionPreferences,
                                  writer: OmniTaskWriter, reader: OmniPlanReader) async throws -> OmniWriteback.Outcome {
        guard OmniPlanSync.Trigger.manual.permitted(preferences()) else { throw ExtensionPreferences.unavailable }
        guard !sync.requiresRefresh else { throw Rule.pending }
        guard !writes.busy, sync.reading == nil else { throw Rule.busy }
        try checkCreation(draft)
        try PlanPolicy.checkInput(draft.values.title, titleField, limit: PlanPolicy.maxTitle)
        var form = draft
        form.values.title = draft.values.title.clean
        guard !form.values.title.isEmpty else { throw Rule.noChange }
        guard store.generation == draft.version else { throw PlanArchivePolicy.stale }
        let work = try store.preferences.workScope.resolve(catalog: store.catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        guard work.allowsProject(form.values.projectID) else { throw PlanWorkScope.outside }
        // apply checks the disk revision, current authorization and pending
        // checkpoint before sending, and owns the sole write/read-back cycle.
        Rule.log.info("Requested inline OmniFocus creation, nested=\(form.values.parentID != nil)")
        return try await writes.apply(form, store: store, sync: sync, preferences: preferences,
                                      writer: writer, reader: reader) {
            store.taskLinks.reload()
            if let issue = store.taskLinks.issue { throw Problem(issue) }
            return store.taskLinks.items
        }
    }
}
