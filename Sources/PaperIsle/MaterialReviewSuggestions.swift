import Foundation
import IsleCore
import OSLog

struct MaterialReviewSuggestions: Sendable {
    typealias Index = MaterialReviewIndex
    typealias Rule = MaterialReviewPolicy
    let task: PlanItem
    let sessionID: UUID
    let library: UUID
    let query: String
    let results: SemanticResults
    private let shelf: Shelf

    init(index: Index, owner: Index.Owner, shelf: Shelf, state: LocalState, blocked: Set<UUID>,
         encoder: SemanticEncoder, sessionID: UUID) throws {
        guard let item = index.task(owner), item.canAddMaterials,
              !blocked.contains(shelf.id), shelf.mode != .example else { throw Rule.stale }
        guard (item.materials?.count ?? 0) < MaterialPolicy.perTask else { throw MaterialPolicy.limit }
        var text = ""
        for c in item.title.prefix(Policy.maxQuery) {
            guard text.utf8.count + c.utf8.count <= ReadingPolicy.maxQueryBytes else { break }
            text.append(c)
        }
        let intent = try SemanticIntent(query: text)
        let skipped = index.excludedMaterials(for: item)
        // Filter before candidate limits. Nothing is written to the source library.
        let source = shelf.library
        var seen = Set<UUID>()
        let documents = try source.documents.filter { doc in
            try Task.checkCancellation()
            guard seen.insert(doc.id).inserted else { throw Rule.stale }
            return source.pendingIdentities[doc.id] == nil && !source.missingReferences.contains(doc.id) &&
                !skipped.contains(EntryKey(library: source.id, document: doc.id))
        }
        let narrowed = Library(id: source.id, name: source.name, revision: source.revision, root: source.root,
                               documents: documents, folders: source.folders, hierarchical: source.hierarchical,
                               markdownNative: source.markdownNative)
        let selection = SemanticSelection(shelves: [Shelf(library: narrowed, mode: shelf.mode)],
                                          state: state, scope: .library(source.id))
        let corpus = try SemanticCorpus(selection: selection, intent: intent)
        results = try SemanticResults.evaluate(corpus, encoder: encoder, allowTaskOverlap: true)
        self.shelf = shelf
        self.sessionID = sessionID
        task = item
        query = text.clean
        library = source.id
    }

    func entry(_ key: EntryKey) throws -> Entry {
        guard library == key.library, results.hits.contains(where: { $0.id == key }),
              let doc = shelf.library.documents.first(where: { $0.id == key.document }) else { throw Rule.stale }
        return Entry(library: shelf.library, mode: shelf.mode, doc: doc)
    }

    static func method(_ hit: SemanticResults.Hit) -> String {
        switch hit.method {
        case .literal: "命中原词"
        case .semantic: "本机语义相近"
        case .overlap: "相同字词片段"
        }
    }
}

extension MaterialReviewSession {
    @MainActor func suggestions(for owner: MaterialReviewIndex.Owner, library: UUID, in model: Workspace,
                                makeEncoder: @escaping @Sendable () -> SemanticEncoder = { SemanticEncoder() })
        async throws -> MaterialReviewSuggestions {
        try check(model)
        guard let shelf = model.shelves.first(where: { $0.id == library }) else { throw Rule.stale }
        let state = model.local
        let result = try await MaterialReviewPage.background {
            try MaterialReviewSuggestions(index: page.index, owner: owner, shelf: shelf, state: state,
                                          blocked: stamp.blocked, encoder: makeEncoder(), sessionID: id)
        }
        try check(model)
        Policy.logger.info("Local task recommendations prepared, hits \(result.results.hits.count, privacy: .public)")
        return result
    }

    @MainActor func attach(_ key: EntryKey, from results: MaterialReviewSuggestions, in model: Workspace) async throws {
        let task = results.task
        guard results.sessionID == id, page.index.task(MaterialReviewIndex.owner(task)) == task,
              !page.index.excludedMaterials(for: task).contains(key)
        else { throw Rule.stale }
        let entry = try results.entry(key)
        try check(entry, in: model)
        try await MaterialReviewPage.background { try Self.verifyDisk(entry) }
        try check(entry, in: model)
        _ = try model.plans.setMaterial(.init(key: key, anchor: nil), on: task, linked: true, version: stamp.version)
    }
}
