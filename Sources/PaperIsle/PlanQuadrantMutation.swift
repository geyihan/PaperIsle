import Foundation
import IsleCore
import OSLog

struct PlanQuadrantMove {
    let item: PlanItem
    let version: UUID
    let config: PlanQuadrantConfig
    let next: [PlanFacet]

    init(item: PlanItem, version: UUID, config: PlanQuadrantConfig, directory: PlanQuadrantDirectory,
         target: PlanQuadrant?, milestone: String?) throws {
        try item.validate()
        guard !item.missing, item.status != .cancelled else { throw OmniWritePolicy.unavailable }
        if let target {
            guard let id = config.tagIDs[target] else { throw OmniWritePolicy.invalidChoice }
            _ = try directory.checked(id)
            if item.origin == .omniFocus && !directory.remote.contains(id) {
                throw Problem("OmniFocus 任务只能移入绑定了 OmniFocus 标签的象限。")
            }
        }
        let ids = item.tags.map(\.id)
        guard let result = try config.rewritten(ids, target: target) else { throw OmniWritePolicy.noChange }
        if let milestone, result.contains(milestone) != ids.contains(milestone) {
            throw Problem("此操作会改变项目里程碑，请先调整标签绑定。")
        }
        let previous = Dictionary(uniqueKeysWithValues: item.tags.map { ($0.id, $0) })
        next = try result.map { id in
            if let tag = previous[id] { return tag }
            return try directory.checked(id)
        }
        self.version = version
        self.config = config
        self.item = item
    }

    @MainActor func validate(in store: PlanStore, enabled: Bool) throws -> PlanWorkScope.Resolution {
        try store.checkRevision(version)
        guard let active = store.preferences.quadrantConfig, active.parentTagID == config.parentTagID,
              active.tagIDs == config.tagIDs, store.items.contains(item) else { throw PlanArchivePolicy.stale }
        let work = try store.preferences.workScope.resolve(catalog: enabled ? store.catalog : nil)
        guard !work.unavailable, work.includes(item) else { throw PlanWorkScope.outside }
        return work
    }

    @MainActor func remoteDraft(in store: PlanStore, enabled: Bool) throws -> OmniEditDraft {
        guard enabled, item.origin == .omniFocus else { throw ExtensionPreferences.unavailable }
        let work = try validate(in: store, enabled: enabled)
        var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items,
                                      version: version, work: work)
        guard var expected = draft.before, !draft.isHistorical else { throw OmniCompletionAccess.history }
        expected.tagIDs = next.map(\.id)
        draft.values.tagIDs = expected.tagIDs
        let change = try draft.change()
        guard change.after == expected, change.note == nil else { throw PlanArchivePolicy.stale }
        return draft
    }

    struct Undo {
        let before: PlanItem
        let after: PlanItem
        let version: UUID

        @MainActor func restore(in store: PlanStore) throws {
            try store.checkRevision(version)
            guard after.origin != .omniFocus, store.items.contains(after) else { throw PlanArchivePolicy.stale }
            try store.save(before, replacing: after)
        }
    }

    @MainActor func applyLocal(in store: PlanStore, enabled: Bool) throws -> Undo {
        guard item.origin != .omniFocus else { throw OmniWritePolicy.invalidChoice }
        _ = try validate(in: store, enabled: enabled)
        if enabled { try store.catalog?.checkLocalTagChanges(next.map(\.id), replacing: item.tags.map(\.id)) }
        var updated = item
        updated.tags = next
        try store.save(updated, replacing: item)
        PlanWorkflow.log.info("Local quadrant tags updated, markdown=\(item.origin == .markdown)")
        return Undo(before: item, after: updated, version: store.generation)
    }
}

extension PlanStore {
    func updateQuadrantConfig(_ config: PlanQuadrantConfig?, directory: PlanQuadrantDirectory, version: UUID) throws {
        try checkRevision(version)
        var next = preferences
        if let config, let previous = preferences.quadrantConfig,
           previous.tagIDs == config.tagIDs, previous.parentTagID == config.parentTagID {
            // Display options remain editable while an external mapping is offline.
            next.quadrantConfig = config
        } else {
            next = try directory.binding(config, to: preferences)
        }
        guard next != preferences else { return }
        try configure(next)
        PlanWorkflow.log.info("Quadrant preferences saved, slots=\(config?.tagIDs.count ?? .zero)")
    }
}

@MainActor enum OmniTagWriteback {
    static func apply(_ plan: OmniTagPlan, store: PlanStore, sync: OmniRefreshController,
                      preferences: () -> ExtensionPreferences, reader: OmniPlanReader,
                      transport: @escaping OmniTaskWriter.Transport = {
                          try OmniFocusScript.run($0, source: OmniTagWriteScript.source)
                      }, links: () throws -> [TaskLink]) async throws -> Bool {
        let access = preferences()
        guard OmniPlanSync.Trigger.manual.permitted(access) else { throw ExtensionPreferences.unavailable }
        guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
        try Task.checkCancellation()
        try store.checkRevision(plan.version)
        let refreshed = try OmniTagPlan(parent: plan.parent.name, names: plan.children.map(\.name),
            exclusive: plan.enableExclusive, version: plan.version, catalog: store.catalog)
        guard refreshed == plan else { throw OmniTagPlan.stale }
        if let milestone = store.preferences.effectiveCapacity.milestoneTagID,
           ([plan.parent] + plan.children).contains(where: { $0.existing == milestone }) {
            throw Problem("标签组与当前里程碑标签冲突，未提交变更。")
        }
        try sync.beginWrite(.editor, operation: .tags, store: store)
        defer { sync.endWrite() }
        OmniWritePolicy.log.info("Confirmed tag group request, additions=\(plan.additions), exclusive=\(plan.enableExclusive)")
        let permit = sync.permit
        let receipt: OmniTagPlan.Receipt
        do {
            receipt = try await permit.scoped { try await OmniTagWriteScript.send(plan, transport: transport) }
        } catch let rejection as TaskNotCreated {
            throw rejection
        } catch {
            sync.wroteTask(.needsRefresh(OmniTagPlan.uncertain))
            throw Problem(OmniTagPlan.uncertain)
        }
        let binding: PlanQuadrantConfig
        do {
            try Task.checkCancellation()
            guard permit.current, access.sameOmniSettings(as: preferences()) else { throw ExtensionPreferences.unavailable }
            try store.checkRevision(plan.version)
            _ = try await OmniPlanSync.run(.manual, store: store, preferences: preferences, reader: reader,
                                           verifyingWrite: true, permit: permit, validateReadback: { snapshot in
                _ = try plan.binding(receipt: receipt, catalog: snapshot.catalog)
            }, links: links)
            binding = try plan.binding(receipt: receipt, catalog: store.catalog)
            sync.wroteVerified()
        } catch {
            sync.wroteTask(.needsRefresh(OmniTagPlan.uncertain))
            throw Problem(OmniTagPlan.uncertain)
        }
        // A local disk error after a verified remote change must never repeat the command.
        do {
            let base = store.preferences.quadrantConfig
                ?? PlanQuadrantConfig(horizon: PlanQuadrantConfig.newSetupHorizon)
            let config = base.replacingBindings(with: binding)
            var next = store.preferences
            if let milestone = next.effectiveCapacity.milestoneTagID, binding.managed.contains(milestone) {
                throw OmniWritePolicy.invalidChoice
            }
            next.quadrantConfig = config
            next.quadrantLocalTags = nil
            try store.configure(next)
        } catch {
            throw Problem("标签组已核对，本机绑定未保存。请从现有标签重新绑定。")
        }
        return receipt.mutuallyExclusiveApplied
    }
}
