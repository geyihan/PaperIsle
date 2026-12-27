import Foundation
import IsleCore
import OSLog

extension MaterialReviewPage {
    private struct ReviewIdentity: Encodable {
        let owner: MaterialReviewIndex.Owner
        let document: EntryKey
        let root: String
    }

    /// Derive a stable local ID without persisting source text or remote identifiers
    /// in a second registry. A rename or completion does not undo deduplication.
    func reviewTask(for link: Link) throws -> PlanItem {
        guard let row = changed.first(where: { $0.id == link }),
              let version = row.version, let entry = index.entries[link.key], row.baseline != nil
        else { throw Rule.stale }
        // Changes of access mode or promotion to primary require a new baseline,
        // but are not a new occurrence of the work.
        let identity = ReviewIdentity(owner: link.owner, document: link.key, root: entry.library.root.absoluteString)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let bytes = try MaterialVersion.digest(encoder.encode(identity) + version.identity)
        guard bytes.count >= MemoryLayout<uuid_t>.size else { throw Rule.stale }
        let id = UUID(uuid: bytes.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
        let project: PlanFacet?
        switch link.owner {
        case .task: project = index.task(link.owner)?.project
        case .project(let id): project = index.projects[id]
        }
        let title = MaterialReviewUI.prefix + ExistingTaskLink.fallbackTitle(entry.doc.title)
        let item = PlanItem(id: id, title: title, key: link.key, project: project)
        try item.validate()
        return item
    }
}

extension MaterialReviewSession {
    @MainActor func createTask(for link: MaterialReviewIndex.Link, in model: Workspace) async throws {
        let item = try page.reviewTask(for: link)
        guard let entry = page.index.entries[link.key] else { throw Rule.stale }
        try check(entry, in: model)
        try await MaterialReviewPage.background { try Self.verifyDisk(entry) }
        try check(entry, in: model)
        guard !model.plans.items.contains(where: { $0.id == item.id || $0.reviewIdentity == item.id })
        else { throw MaterialReviewUI.duplicate }
        try model.plans.save(item, replacing: nil)
        Policy.logger.info("Created local material review task")
    }
}
