import Foundation
import IsleCore
import IsleStorage
import OSLog

/// Only the desktop can turn a reviewed local draft into a task. A proposal's
/// project handle belongs to an export and is never a planner destination.
@MainActor
struct MCPProposalTask {
    private enum Rule {
        static let busy = Problem("计划正在编辑或同步，或工作区尚未就绪。请稍后再试，草稿已保留。")
        static let source = Problem("来源文档未挂载、尚未同步或版本已变更，无法核对原文。草稿已保留。")
        static let conflict = Problem("这份草稿对应的任务已变更。请在计划中心核对，草稿已保留。")
        static let cleanup = Problem("本机任务已创建，但未能移除草稿。请刷新后重试，纸屿会先核对已有任务，避免重复创建。")
    }

    let draft: MCPProposalDrafts.Draft
    let item: PlanItem
    let recovering: Bool
    private let home: URL
    private let version: UUID
    private let zone: TimeZone
    private let enabled: Bool
    private let verifyDraft: @Sendable () throws -> Void

    private init(draft: MCPProposalDrafts.Draft, item: PlanItem, recovering: Bool,
                 home: URL, version: UUID, zone: TimeZone, enabled: Bool,
                 verifyDraft: @escaping @Sendable () throws -> Void) {
        self.draft = draft
        self.item = item
        self.recovering = recovering
        self.home = home
        self.version = version
        self.zone = zone
        self.enabled = enabled
        self.verifyDraft = verifyDraft
    }

    static func prepare(_ draft: MCPProposalDrafts.Draft, in model: Workspace) async throws -> Self {
        try available(model)
        let store = model.plans
        let home = model.files.home, version = store.generation, zone = TimeZone.current
        let enabled = model.omniEnabled
        let verifyPlan = store.reviewRevisionCheck()
        let check = try await MaterialReviewPage.background {
            try verifyPlan()
            return try MCPProposalDrafts.revisionCheck(draft, home: home)
        }
        let schedule = try draft.schedule?.resolved(in: zone)
        var clock: PlanClock?
        if let hour = schedule?.hour, let minute = schedule?.minute {
            clock = PlanClock(hour: hour, minute: minute)
        }
        // The draft ID is issued locally on approval. Reuse it for every
        // attempt, including recovery after plan publication but before cleanup.
        var item = PlanItem(id: draft.id, title: draft.title, planned: schedule?.day, due: schedule?.due,
                            plannedClock: clock, estimatedMinutes: draft.schedule?.estimatedMinutes)
        if let citations = draft.citations {
            try item.appendMaterials(citations.map {
                TaskMaterial(key: EntryKey(library: $0.source.library, document: $0.source.document), anchor: nil)
            })
        }
        try item.validate()
        let existing = store.items.first { $0.id == item.id || $0.reviewIdentity == item.id }
        let preview = Self(draft: draft, item: item, recovering: existing != nil, home: home,
                           version: version, zone: zone, enabled: enabled, verifyDraft: check)
        try preview.verify(model)
        if let existing {
            guard preview.matches(existing) else { throw Rule.conflict }
        } else {
            let work = try store.preferences.workScope.resolve(catalog: enabled ? store.catalog : nil)
            guard !work.unavailable else { throw PlanWorkScope.unavailable }
            guard work.includes(item) else { throw PlanWorkScope.outside }
            _ = try preview.sources(in: model)
        }
        return preview
    }

    private static func available(_ model: Workspace, committing: Bool = false) throws {
        try Task.checkCancellation()
        guard model.calendarWorkspaceReady, !model.inProgress, !model.editingPlan,
              !model.planner.homeDraft, !model.planner.homeDialog, !model.omniWrites.busy,
              model.omniRefresh.reading == nil, committing || !model.planner.planWrites.busy else { throw Rule.busy }
        guard model.plans.issue == nil else { throw PlanArchivePolicy.unavailable }
    }

    private func verify(_ model: Workspace, committing: Bool = false) throws {
        try Self.available(model, committing: committing)
        guard model.files.home == home, version == model.plans.generation, enabled == model.omniEnabled,
              zone == .current else { throw PlanArchivePolicy.stale }
    }

    private func matches(_ persisted: PlanItem) -> Bool {
        var expected = item
        // PlanStore records the first scheduled day on insertion.
        expected.original = expected.planned
        return expected == persisted && expected.title.utf8.elementsEqual(persisted.title.utf8)
    }

    private func sources(in model: Workspace) throws -> [Entry] {
        try (draft.citations ?? []).map { citation in
            let source = citation.source
            let key = EntryKey(library: source.library, document: source.document)
            guard model.markdownNotices[key.library] == nil, let entry = model.materialEntry(key),
                  CitationDocument(entry: entry).stable,
                  entry.doc.title.utf8.elementsEqual(citation.title.utf8) else { throw Rule.source }
            if citation.scopedDigest != nil {
                // Folder grants compute a revision over a restricted view.
                // The approved document digest is checked off the main actor.
                guard entry.library.markdownNative else { throw Rule.source }
            } else if entry.library.revision != source.revision { throw Rule.source }
            return entry
        }
    }

    /// A native Markdown selection scans its directory. Load the chosen
    /// documents together once per library even when several were cited.
    private nonisolated static func verifySources(_ entries: [Entry],
                                                  citations: [MCPAccess.ProposalCitation]) throws {
        guard entries.count == citations.count else { throw Rule.source }
        for (entry, citation) in zip(entries, citations) {
            if let digest = citation.scopedDigest,
               try MCPAccess.ProposalCitation.scopedDigest(for: entry.doc) != digest { throw Rule.source }
        }
        for group in Dictionary(grouping: entries, by: { $0.id.library }).values {
            try Task.checkCancellation()
            try autoreleasepool {
                let ids = Set(group.map(\.id.document))
                guard let first = group.first, ids.count == group.count,
                      let disk = try? LibraryStore.loadSelection(in: first.library, ids: ids),
                      disk.id == first.id.library, disk.revision == first.library.revision,
                      disk.documents.count == group.count else { throw Rule.source }
                for entry in group {
                    guard let doc = disk.documents.first(where: { $0.id == entry.id.document }),
                          CitationDocument(entry: entry).matches(Entry(library: disk, mode: entry.mode, doc: doc))
                    else { throw Rule.source }
                }
            }
        }
    }

    private func create(in model: Workspace) async throws {
        let entries = try sources(in: model)
        var picked = [EntryKey: CustomerWorkbenchDocuments.Revision]()
        for entry in entries {
            guard let shelf = model.shelves.first(where: { $0.id == entry.id.library }) else { throw Rule.source }
            picked[entry.id] = .init(shelf)
        }
        let submission = PlanForm.Submission(PlanForm(item, choices: []), picked: picked, model: model)
        if !entries.isEmpty {
            try await MaterialReviewPage.background { [draft] in
                try Self.verifySources(entries, citations: draft.citations ?? [])
            }
            try verify(model)
        }
        let saved = try await submission.persist(in: model, replacing: nil) {
            try verify(model, committing: true)
            try verifyDraft()
            _ = try sources(in: model)
        }
        guard matches(saved) else { throw Rule.conflict }
        MCPProposalDrafts.Rule.log.info("Created local task from reviewed draft")
    }

    func confirm(in model: Workspace) async throws {
        try verify(model)
        if !recovering { try await create(in: model) }
        guard let current = model.plans.items.first(where: { $0.id == item.id }), matches(current)
        else { throw Rule.conflict }
        let verifyPlan = model.plans.reviewRevisionCheck()
        do {
            // Once the plan has committed, complete cleanup even if the UI
            // task was cancelled. Any failure leaves an idempotent retry.
            try await Task.detached(priority: .userInitiated) { [draft, home] in
                try MCPProposalDrafts.finish(draft, home: home, verifyPlan: verifyPlan)
            }.value
            MCPProposalDrafts.Rule.log.info("Removed reviewed task draft, recovered=\(recovering)")
        } catch {
            MCPProposalDrafts.Rule.log.warning("Reviewed local task exists but draft cleanup was blocked")
            throw Rule.cleanup
        }
    }
}
