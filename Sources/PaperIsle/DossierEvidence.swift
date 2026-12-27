import Foundation
import IsleCore
import IsleStorage
import OSLog

/// A project may include completed tasks or have no enclosing customer.
/// Keep only the exact, readable editions that the dossier actually displays.
struct ProjectDossierDecisions: Sendable {
    let materials: [ProjectDelivery.Material]
    let rows: [MeetingBriefSource]
    let unavailable: Int
    let documents: [EntryKey: CitationDocument]
    private let registry: MeetingBriefSourceIndex
    private let home: URL

    init(input: DeliveryInput, delivery: ProjectDelivery, home: URL, catalog: OmniCatalog,
         work: PlanWorkScope, documents: [String: [EntryKey]], items: [PlanItem], links: [TaskLink],
         shelves: [Shelf], blocked: Set<UUID>, pending: Set<EntryKey> = [],
         checkAccess: @Sendable () throws -> Void) throws {
        try self.init(context: input.context, lastSync: input.synced, delivery: delivery, home: home,
                      catalog: catalog, work: work, documents: documents, items: items, links: links,
                      shelves: shelves, blocked: blocked, pending: pending, checkAccess: checkAccess)
    }

    init(context: ReportContext, lastSync: Date, delivery: ProjectDelivery, home: URL, catalog: OmniCatalog,
         work: PlanWorkScope, documents: [String: [EntryKey]], items: [PlanItem], links: [TaskLink],
         shelves: [Shelf], blocked: Set<UUID>, pending: Set<EntryKey> = [],
         checkAccess: @Sendable () throws -> Void) throws {
        try Task.checkCancellation()
        try context.validate()
        try PlanPolicy.validateDate(lastSync)
        let filter = context.filter
        guard context.kind == .project, context.zone == TimeZone.current.identifier,
              let project = filter.projectID, delivery.projectID == project, delivery.projectFilter == filter,
              home.isFileURL,
              blocked.count <= CitationPolicy.maxShelves,
              pending.count <= EditorRestorePolicy.maxTabs + DraftPolicy.maxItems else { throw ReportPolicy.invalid }
        try CustomerWorkbenchDocuments.validate(documents: [:], shelves: shelves, indexes: [:])
        try checkAccess()
        let registry = try MeetingBriefSourceIndex(home: home)
        let owner = try DossierEvidenceOwnership(projectID: project, folderID: filter.folderID,
            sources: filter.sources, catalog: catalog, work: work, documents: documents, items: items,
            links: links, lastSync: lastSync, registry: registry)
        var candidates = Set(delivery.materials.map(\.id))
        guard candidates.count == delivery.materials.count,
              catalog.projects.first(where: { $0.id == project })?.name.utf8.elementsEqual(delivery.name.utf8) == true
        else { throw ReportPolicy.stale }
        candidates.formIntersection(owner.keys)
        candidates.subtract(pending)
        try checkAccess()
        let drafts = try DraftStore.load(home: home)
        for draft in drafts.items {
            candidates.remove(EntryKey(library: draft.libraryID, document: draft.documentID))
        }

        let verified = try Self.read(candidates, shelves: shelves, blocked: blocked, owner: owner,
                                     checkAccess: checkAccess)
        var unavailable = delivery.materials.count - verified.count
        var visible = [EntryKey: CitationDocument]()
        var materials = [ProjectDelivery.Material](), rows = [MeetingBriefSource]()
        for material in delivery.materials {
            try Task.checkCancellation()
            guard let citation = verified[material.id] else { continue }
            let entry = citation.entry
            guard material.title?.utf8.elementsEqual(entry.doc.title.utf8) == true,
                  material.library?.utf8.elementsEqual(entry.library.name.utf8) == true
            else { throw CitationPolicy.stale }
            if let occurrence = owner.saved[material.id] {
                let decisions: [MeetingBriefDecision]
                do {
                    decisions = try MeetingBriefSourceExtractor.decisions(in: entry.doc.body)
                } catch is Problem {
                    // Reject this entire note, including any earlier valid lines.
                    // Access, registry and batch failures still abort the edition.
                    try Task.checkCancellation()
                    unavailable += 1
                    ReportPolicy.log.warning("Skipped invalid dossier meeting conclusions")
                    continue
                }
                // An empty conclusion section is neither an unavailable source
                // nor permission to show the note as an ordinary document.
                guard !decisions.isEmpty else { continue }
                rows.append(MeetingBriefSource(occurrence: occurrence, projectIDs: [project],
                                               citation: citation, decisions: decisions))
            } else {
                guard !registry.excluded.contains(material.id) else { throw MeetingNotePolicy.stale }
                materials.append(material)
            }
            visible[material.id] = citation
        }
        rows.sort {
            $0.modified == $1.modified ? $0.occurrence < $1.occurrence : $0.modified > $1.modified
        }
        try registry.check()
        try drafts.verifyArchiveSnapshot(in: home)
        try checkAccess()
        try Task.checkCancellation()
        self.registry = registry
        self.home = home
        self.materials = materials
        self.rows = rows
        self.documents = visible
        self.unavailable = unavailable
        ReportPolicy.log.debug("Verified dossier sources, materials \(materials.count, privacy: .public), notes \(rows.count, privacy: .public)")
    }

    /// Charge notes and ordinary materials to the same batch before reading
    /// selected files. Never search another library for a missing document.
    private static func read(_ keys: Set<EntryKey>, shelves: [Shelf], blocked: Set<UUID>,
                             owner: DossierEvidenceOwnership,
                             checkAccess: @Sendable () throws -> Void) throws -> [EntryKey: CitationDocument] {
        var remaining = MeetingBriefSourceBudget.batch, verified = [EntryKey: CitationDocument]()
        guard !keys.isEmpty else { return verified }
        let libraries = Set(keys.map(\.library))
        for shelf in shelves where libraries.contains(shelf.id) && !blocked.contains(shelf.id) && shelf.mode != .example {
            try Task.checkCancellation()
            let library = shelf.library
            guard library.root.isFileURL else { throw CitationPolicy.invalid }
            var selected = [UUID: CitationDocument]()
            for doc in library.documents {
                try Task.checkCancellation()
                guard keys.contains(EntryKey(library: library.id, document: doc.id)) else { continue }
                let citation = CitationDocument(entry: Entry(library: library, mode: shelf.mode, doc: doc))
                guard citation.stable else { continue }
                do { try MeetingBriefSourceBudget.reserve(citation.entry, remaining: &remaining) }
                catch is Problem { throw CitationPolicy.oversized }
                selected[doc.id] = citation
            }
            guard !selected.isEmpty else { continue }
            try checkAccess()
            let disk: Library
            do {
                disk = try LibraryStore.loadSelection(at: library.root, ids: Set(selected.keys),
                                                      expectedLibraryID: library.id)
            } catch {
                try Task.checkCancellation()
                try checkAccess()
                ReportPolicy.log.warning("Skipped inaccessible dossier library")
                continue
            }
            try checkAccess()
            guard disk.id == library.id, disk.name.utf8.elementsEqual(library.name.utf8),
                  disk.revision == library.revision else { continue }
            for doc in disk.documents {
                try Task.checkCancellation()
                guard let citation = selected[doc.id],
                      citation.matches(Entry(library: disk, mode: shelf.mode, doc: doc)) else { continue }
                do {
                    try PlanPolicy.validateDate(doc.modified)
                    try LibraryFormat.validateName(doc.title)
                    guard try owner.verified(citation.entry) else { continue }
                } catch is Problem {
                    ReportPolicy.log.warning("Skipped invalid dossier source")
                    continue
                }
                verified[citation.id] = citation
            }
        }
        return verified
    }

    func check() throws { try registry.check() }

    @MainActor func monitor() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await LocalArchiveFile<MeetingNotePolicy>.monitor(home: home, allowMissing: true) {
                    try registry.check()
                }
            }
            group.addTask {
                try await LocalArchiveFile<MeetingActionLedgerPolicy>.monitor(home: home, allowMissing: true) {
                    try registry.check()
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}
