import Foundation
import IsleCore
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
        let updated = try LibraryStore.organize(change, in: library, imagePolicy: imagePolicy) { proposed in
            // Folder renaming and reordering never invalidate a document or
            // a target folder. They need no access to the local draft file.
            guard proposed.folders.count < library.folders.count || proposed.documents != library.documents else { return }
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
                      old != current else { continue }
                guard editor.root == library.root, old == editor.original,
                      old.body.utf8.elementsEqual(editor.original.body.utf8) else { throw WritingPolicy.organizationConflict }
                if let prior = editor.prior {
                    guard let stored = drafts.items.first(where: { $0.id == editor.id }),
                          stored == prior, stored.body.utf8.elementsEqual(prior.body.utf8) else { throw DraftPolicy.stale }
                }
                let merged = try reconcile(editor.input, original: editor.original, current: current, in: proposed)
                updates[editor.id] = Update(document: current, input: merged, prior: editor.prior)
            }
            publication = try drafts.prepareOrganization(from: library, to: proposed, updates: updates)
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

    static func reconcile(_ input: EditorInput, original: Document, current: Document,
                          in library: Library) throws -> EditorInput {
        do { return try EditorOrganization.merge(original: original, current: current, input: input, in: library) }
        catch {
            DraftPolicy.log.error("Organization rejected conflicting editor or draft metadata")
            throw WritingPolicy.organizationConflict
        }
    }
}
