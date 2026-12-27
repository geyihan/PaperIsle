import Foundation
import IsleCore
import OSLog

/// Opening, inspecting a source and confirming a snapshot are independent
/// operations. Only saveSnapshot can publish an observation.
struct ProjectDossierSession: Identifiable, Sendable {
    private enum Issue {
        static let saved = Problem("项目快照已保存。档案来源已变化或暂时无法读取，请重新打开核对。")
    }
    static var savedButStale: Problem { Issue.saved }

    let id = UUID()
    let dossier: ProjectDossier
    private let input: DeliveryInput
    private let access: ProjectDossierSessionGuard
    private let home: URL
    private let drafts: DraftStore?

    @MainActor private static func pending(_ model: Workspace) -> Set<EntryKey> {
        Set(model.editorTabs.compactMap { tab in
            tab.needsDecision || tab.pendingInput || tab.closing || tab.sourceChanged ? tab.key : nil
        })
    }

    @MainActor static func load(_ model: Workspace, input: DeliveryInput,
                                delivery: ProjectDelivery) async throws -> Self {
        let access = try ProjectDossierSessionGuard(model, input: input)
        let drafts = model.drafts, home = model.files.home
        let dossier = try await ProjectDossier.load(model, input: input, delivery: delivery,
                                                    access: access, pending: pending(model))
        let session = Self(dossier: dossier, input: input, access: access, home: home,
                           drafts: dossier.decisions.documents.isEmpty ? nil : drafts)
        try session.check(model)
        ReportPolicy.log.info("Prepared read-only project dossier")
        return session
    }

    @MainActor private func checkWindow(_ model: Workspace) throws {
        try access.checkWindow(model)
        let documents = dossier.decisions.documents
        guard !documents.isEmpty else { return }
        guard drafts != nil, let current = model.drafts,
              !current.items.contains(where: {
                  documents[EntryKey(library: $0.libraryID, document: $0.documentID)] != nil
              }), Self.pending(model).isDisjoint(with: documents.keys)
        else { throw CitationHandoff.blocked }
    }

    @MainActor func current(_ model: Workspace) -> Bool {
        do { try checkWindow(model); return true }
        catch { return false }
    }

    private func checkEvidence() throws {
        try dossier.decisions.check()
        try drafts?.verifyArchiveSnapshot(in: home)
        try dossier.history.checkRevision()
    }

    @MainActor func check(_ model: Workspace) throws {
        try checkWindow(model)
        try access.check(model)
        try checkEvidence()
    }

    @MainActor func preview(_ key: EntryKey, in model: Workspace) async throws -> Entry {
        try checkWindow(model)
        guard let expected = dossier.decisions.documents[key],
              let current = model.materialEntry(key), expected.matches(current) else { throw CitationPolicy.stale }
        try await MaterialReviewPage.background {
            try access.checkSources()
            try checkEvidence()
            try BriefingEvidence.verifyMaterials([key: expected], checkAccess: access.checkAccess)
        }
        try check(model)
        guard let latest = model.materialEntry(key), expected.matches(latest) else { throw CitationPolicy.stale }
        return latest
    }

    @MainActor func saveSnapshot(_ model: Workspace) async throws -> Self {
        try check(model)
        guard dossier.history.canConfirm else { throw ReportPolicy.stale }
        try await MaterialReviewPage.background {
            try access.checkAccess()
            try checkEvidence()
            try BriefingEvidence.verifyMaterials(dossier.decisions.documents, checkAccess: access.checkAccess)
        }
        // confirm holds the same directory lock as plan, link and draft
        // writers. Keep the live permission and revision check inside it.
        try dossier.history.confirm {
            try check(model)
        }
        ReportPolicy.log.info("Confirmed project dossier snapshot")
        do {
            try access.checkWindow(model)
            return try await Self.load(model, input: input, delivery: dossier.delivery)
        } catch {
            // Publication already succeeded. Do not invite a repeat write.
            ReportPolicy.log.warning("Project dossier saved but refresh was interrupted")
            throw Self.savedButStale
        }
    }

    @MainActor func monitor(_ model: Workspace) async throws {
        // Source sheets hold copies of this session. A failed watch expires all
        // of them, while cancelling the watch to confirm a snapshot must not.
        defer {
            if !Task.isCancelled { access.invalidate() }
        }
        try checkWindow(model)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await access.monitor(model) }
            group.addTask { try await dossier.history.monitor() }
            group.addTask { try await dossier.decisions.monitor() }
            if !dossier.decisions.documents.isEmpty {
                group.addTask {
                    try await BriefingEvidence.monitorMaterials(dossier.decisions.documents,
                                                                 checkAccess: access.checkAccess)
                }
            }
            if let drafts {
                group.addTask {
                    try await LocalArchiveFile<DraftPolicy>.monitor(home: home, allowMissing: true) {
                        try drafts.verifyArchiveSnapshot(in: home)
                    }
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}
