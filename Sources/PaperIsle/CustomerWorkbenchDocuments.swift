import Foundation
import IsleCore
import OSLog

/// A folder overview always represents the complete, currently visible
/// branch. A prior selection or a filtered outline cannot define membership.
struct CustomerWorkbenchDocuments: Sendable {
    struct Revision: Equatable, Sendable {
        let mount: Mount
        let revision: UUID

        init(_ shelf: Shelf) {
            mount = shelf.mount
            revision = shelf.library.revision
        }
    }

    private enum Limits {
        static let shelves = Desktop.maxMounts + [AccessMode.local, .example].count
    }

    let rows: [OmniProjectDocumentPage.Row]
    let available: Int

    init(projectIDs: [String], folderID: String, sources: CustomerSources, catalog: OmniCatalog,
         workScope: PlanWorkScope, documents: [String: [EntryKey]], items: [PlanItem],
         shelves: [Shelf], indexes: [UUID: LibraryIndex], directories: [CustomerDirectory] = []) throws {
        try Task.checkCancellation()
        guard TaskLinkPolicy.validID(folderID), projectIDs.count <= OmniCatalog.maxProjects,
              projectIDs.allSatisfy(TaskLinkPolicy.validID), items.count <= PlanPolicy.maxItems
        else { throw PlanPolicy.invalid }
        let folders = try OmniFolderIndex(catalog: catalog, work: workScope.resolve(catalog: catalog))
        guard let expected = try folders.projectIDs(in: folderID),
              expected.count == projectIDs.count, expected == Set(projectIDs) else {
            PlanArchivePolicy.log.warning("Rejected an outdated customer document scope")
            throw OmniFolderIndex.unavailable
        }
        // The project page emits loaded documents first, then retained links
        // whose exact library or document is absent. Never search by name.
        let page = try OmniProjectDocumentPage(projectIDs: projectIDs, editable: nil, catalog: catalog,
                                               documents: documents, items: items, shelves: shelves,
                                               indexes: indexes, query: "", sources: sources, customer: folderID,
                                               directories: directories, workScope: workScope)
        let count = page.rows.lazy.filter(\.available).count
        rows = page.rows
        available = count
        PlanArchivePolicy.log.debug("Prepared customer documents, total \(page.rows.count, privacy: .public), available \(count, privacy: .public)")
    }

    static func validate(documents: [String: [EntryKey]], shelves: [Shelf],
                                 indexes: [UUID: LibraryIndex]) throws {
        // A key may be shared by several projects, never repeated in a
        // single project's stored links. Absent projects retain their links.
        var remaining = PlanArchivePolicy.maxProjectDocuments
        guard documents.count <= remaining else { throw PlanArchivePolicy.tooManyDocuments }
        for (project, keys) in documents {
            try Task.checkCancellation()
            guard keys.count <= remaining else { throw PlanArchivePolicy.tooManyDocuments }
            guard TaskLinkPolicy.validID(project), !keys.isEmpty, Set(keys).count == keys.count
            else { throw PlanArchivePolicy.invalidSync }
            remaining -= keys.count
        }

        guard shelves.count <= Limits.shelves, Set(shelves.map(\.id)).count == shelves.count
        else { throw ExistingTaskLink.staleDocument }
        for shelf in shelves {
            try Task.checkCancellation()
            let library = shelf.library
            guard library.documents.count <= Policy.maxTopics,
                  Set(library.documents.map(\.id)).count == library.documents.count
            else { throw ExistingTaskLink.staleDocument }
            // A missing index simply omits the breadcrumb. An old index must
            // not supply labels from a different folder tree.
            if let index = indexes[shelf.id] {
                guard index.byID.count == library.folders.count,
                      library.folders.allSatisfy({ index.byID[$0.id] == $0 })
                else { throw ExistingTaskLink.staleDocument }
            }
        }
    }
}

extension OmniProjectDocumentPage.Row {
    @MainActor
    func reveal(in model: Workspace, store: PlanStore, version: UUID,
                revisions: [CustomerWorkbenchDocuments.Revision]) throws {
        guard model.omniEnabled, !model.inProgress else { throw ExistingTaskLink.busy }
        try checkCurrent(shelves: model.shelves, store: store, version: version, revisions: revisions)
        try model.revealPlan(PlanItem(title: title, key: id))
        if let hit, !hit.term.isEmpty {
            model.selection.materialResult = (id, hit)
            model.readingActions.send(.searchResult)
        }
    }

    @MainActor
    func checkCurrent(shelves: [Shelf], store: PlanStore, version: UUID,
                      revisions: [CustomerWorkbenchDocuments.Revision]) throws {
        guard available, revisions == shelves.map(CustomerWorkbenchDocuments.Revision.init),
              let library = shelves.firstIndex(where: { $0.id == id.library }),
              library == shelves.lastIndex(where: { $0.id == id.library })
        else { throw ExistingTaskLink.staleDocument }
        let documents = shelves[library].library.documents
        guard let document = documents.firstIndex(where: { $0.id == id.document }),
              document == documents.lastIndex(where: { $0.id == id.document }),
              documents[document].title == title else { throw ExistingTaskLink.staleDocument }
        try store.checkRevision(version)
        // Omni-only pages omit origin labels. A manual link, local task,
        // Markdown source or unlinked search result stands on its own.
        if source.projects == .zero, source.tasks > .zero,
           source.origins.allSatisfy({ $0 == .omniFocus }) {
            try store.taskLinks.checkRevision()
        }
    }
}
