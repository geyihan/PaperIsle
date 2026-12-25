import Foundation
import IsleCore
import IsleStorage
import OSLog

/// Capture values on the main actor. Merging, hashing and both file operations
/// run on the same worker as the library change.
struct OrganizationCommit: Sendable {
    struct Editor: Sendable {
        let id: UUID
        let original: Document
        let existing: Bool
        let root: URL
        let input: EditorInput
        let prior: DraftRecord?

        @MainActor init(_ tab: EditorSession) {
            id = tab.id
            original = tab.original
            existing = tab.existing
            root = tab.openedRoot
            input = tab.input
            prior = tab.restorationDraft
        }
    }

    struct Update: Sendable {
        let document: Document
        let input: EditorInput
        let prior: DraftRecord?
    }

    let library: Library
    let drafts: DraftStore?
    let updates: [UUID: Update]
    let draftFailure: Bool

    static func apply(_ change: LibraryChange, in library: Library, editors: [Editor],
                      drafts: DraftStore?, imagePolicy: ImageMovePolicy = .move) throws -> Self {
        var updates = [UUID: Update]()
        var publication: DraftStore.Publication?
        var preview: Library?
        let relocated: Set<UUID>
        switch change {
        case .rename(let folder, _), .moveFolder(let folder, _):
            relocated = library.markdownNative ? library.documentIDs(in: folder) : []
        default:
            relocated = []
        }
        func prepare(_ proposed: Library, rewritten: Set<UUID> = []) throws {
            // A folder-only change can still replace Markdown files on disk.
            // Its per-document timestamps are available only after the write.
            guard !relocated.isEmpty || proposed.folders.count < library.folders.count ||
                    proposed.documents != library.documents else { return }
            // An empty archive loads successfully. A missing store means that
            // the targets of closed drafts could not be checked.
            guard let drafts else { throw DraftPolicy.unavailable }
            for editor in editors where editor.input.libraryID == library.id {
                if let folder = editor.input.folderID, library.folders.contains(where: { $0.id == folder }),
                   !proposed.folders.contains(where: { $0.id == folder }) {
                    throw WritingPolicy.folderInUse
                }
                guard editor.existing,
                      let old = library.documents.first(where: { $0.id == editor.original.id }),
                      let current = proposed.documents.first(where: { $0.id == old.id }),
                      old != current || relocated.contains(old.id) else { continue }
                guard editor.root == library.root, old == editor.original,
                      old.body.utf8.elementsEqual(editor.original.body.utf8) else { throw WritingPolicy.organizationConflict }
                if let prior = editor.prior {
                    guard let stored = drafts.items.first(where: { $0.id == editor.id }),
                          stored == prior, stored.body.utf8.elementsEqual(prior.body.utf8) else { throw DraftPolicy.stale }
                }
                let merged = try reconcile(editor.input, original: editor.original, current: current,
                                           in: proposed, rewritten: rewritten)
                updates[editor.id] = Update(document: current, input: merged, prior: editor.prior)
            }
            publication = try drafts.prepareOrganization(from: library, to: proposed, updates: updates, rewritten: rewritten)
        }
        let updated = try LibraryStore.organize(change, in: library, imagePolicy: imagePolicy) { proposed in
            if library.markdownNative { preview = proposed }
            try prepare(proposed)
        }
        do {
            if let preview {
                let ids = Set(editors.filter { $0.existing && $0.input.libraryID == library.id }.map(\.original.id))
                    .union((drafts?.items ?? []).filter { $0.existing && $0.libraryID == library.id }.map(\.documentID))
                let rewritten = try verifiedRewrites(ids, relocated: relocated, from: library,
                                                     preview: preview, committed: updated)
                if !rewritten.isEmpty {
                    updates.removeAll()
                    publication = nil
                    try prepare(updated, rewritten: rewritten)
                    DraftPolicy.log.info("Rechecked Markdown draft timestamps: \(rewritten.count, privacy: .public)")
                }
            }
        } catch {
            // No draft has been published. Keep the original tab inputs too:
            // a simultaneous external edit must never become their new base.
            DraftPolicy.log.error("Markdown organization changed during draft reconciliation")
            return Self(library: updated, drafts: drafts, updates: [:], draftFailure: true)
        }
        do {
            let archive = try publication?.publish() ?? drafts
            DraftPolicy.log.info("Organization updated open editors: \(updates.count, privacy: .public)")
            return Self(library: updated, drafts: archive, updates: updates, draftFailure: false)
        } catch {
            // The manifest is already durable. Never roll it back over a newer
            // edit, or claim that the old archive matches the new revision.
            DraftPolicy.log.error("Organization committed but draft publication failed")
            return Self(library: updated, drafts: drafts, updates: updates, draftFailure: true)
        }
    }

    /// A Markdown commit rescans in filename order. Compare by stable ID and
    /// permit only a new timestamp at a path or header that we just changed.
    static func verifiedRewrites(_ ids: Set<UUID>, relocated: Set<UUID>, from before: Library,
                                 preview: Library, committed: Library) throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        guard before.markdownNative, preview.markdownNative, committed.markdownNative,
              before.id == preview.id, before.id == committed.id,
              before.root == preview.root, before.root == committed.root,
              preview.folders == committed.folders, committed.pendingIdentities.isEmpty else {
            throw WritingPolicy.organizationConflict
        }
        var changed = Set<UUID>()
        for old in before.documents where ids.contains(old.id) {
            guard var expected = preview.documents.first(where: { $0.id == old.id }),
                  let stored = committed.documents.first(where: { $0.id == old.id }) else {
                throw WritingPolicy.organizationConflict
            }
            if expected.modified != stored.modified {
                guard old.tags != expected.tags || old.folderID != expected.folderID || relocated.contains(old.id)
                else { throw WritingPolicy.organizationConflict }
                expected.modified = stored.modified
                changed.insert(old.id)
            }
            guard expected == stored,
                  LibraryBaseline.digest(expected, path: nil) == LibraryBaseline.digest(stored, path: nil)
            else { throw WritingPolicy.organizationConflict }
        }
        return changed
    }

    static func reconcile(_ input: EditorInput, original: Document, current: Document,
                          in library: Library, rewritten: Set<UUID>) throws -> EditorInput {
        var base = original
        if rewritten.contains(base.id) { base.modified = current.modified }
        do { return try EditorOrganization.merge(original: base, current: current, input: input, in: library) }
        catch {
            DraftPolicy.log.error("Organization rejected conflicting editor or draft metadata")
            throw WritingPolicy.organizationConflict
        }
    }
}
