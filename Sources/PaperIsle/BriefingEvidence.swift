import Foundation
import IsleCore
import IsleStorage

/// Keep an allowlist of only the visible, readable entries. The complete
/// document index also contains excluded notes and is not a preview source.
struct BriefingEvidence: Sendable {
    let materials: BriefingMaterials?
    let documents: [EntryKey: CitationDocument]
    var sources: MeetingBriefSourceIndex? { includeNotes ? registry : nil }

    private let includeNotes: Bool
    private let registry: MeetingBriefSourceIndex
    private let journal: MaterialReviewJournal?
    private let drafts: DraftStore?

    @MainActor static func load(_ model: Workspace, stamp: MaterialReviewStamp, scope: BriefingScope,
                                catalog: OmniCatalog, lastSync: Date, includeMaterials: Bool,
                                includeNotes: Bool, occurrence: String?,
                                checkGrant: @escaping @Sendable () throws -> Void) async throws -> Self {
        try checkGrant()
        guard stamp.customer == scope.customer, stamp.enabled, stamp.ready,
              stamp == MaterialReviewStamp(model, customer: scope.customer) else { throw MaterialReviewPolicy.stale }
        let store = model.plans, files = model.files
        let items = store.items, projectDocuments = store.projectDocuments, work = store.preferences.workScope
        let shelves = model.shelves, links = model.taskLinks.items, digest = model.taskLinks.reportDigest
        let permit = model.omniRefresh.permit, drafts = model.drafts
        let checkAccess: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            try checkGrant()
            guard permit.current else { throw MaterialReviewPolicy.stale }
            try stamp.checkAccess(files)
        }
        // A tracked note must not consume the material hashing budget or
        // expose its title when the user selected only ordinary materials.
        let registry = try await MaterialReviewPage.background {
            if includeNotes {
                return try MeetingBriefSourceIndex(home: files.home, customer: scope.customer, catalog: catalog,
                    work: work, documents: projectDocuments, items: items, links: links, lastSync: lastSync,
                    shelves: shelves, blocked: stamp.blocked, omitting: occurrence, checkAccess: checkAccess)
            }
            try checkAccess()
            return try MeetingBriefSourceIndex(home: files.home)
        }
        try checkGrant()
        guard permit.current, !model.taskTransfer.busy, model.taskLinks.issue == nil,
              model.taskLinks.reportDigest == digest else { throw MaterialReviewPolicy.stale }
        let review: MaterialReviewSession?
        if includeMaterials {
            try checkAccess()
            guard let result = try await MaterialReviewSession.load(model, stamp: stamp, excluding: registry.excluded)
            else { throw MaterialReviewPolicy.stale }
            review = result
        } else { review = nil }
        return try await MaterialReviewPage.background {
            try checkAccess()
            try registry.check()
            var materials: BriefingMaterials?
            var documents = [EntryKey: CitationDocument]()
            if let page = review?.page {
                let result = try BriefingMaterials(page: page, projectIDs: scope.projectIDs, excluding: registry.excluded)
                for row in result.rows where row.accessible {
                    try Task.checkCancellation()
                    guard let entry = page.index.entries[row.key] else { throw CitationPolicy.stale }
                    documents[row.key] = CitationDocument(entry: entry)
                }
                // Charge both selections to the same batch the monitor will
                // verify, without reopening the notes we just read.
                try verifyMaterials(documents, budget: registry.remainingBytes, checkAccess: checkAccess)
                materials = result
            }
            for source in registry.rows {
                try Task.checkCancellation()
                guard source.occurrence != occurrence, source.projectIDs.isSubset(of: scope.projectIDs),
                      !source.projectIDs.isEmpty, documents.updateValue(source.citation, forKey: source.id) == nil
                else { throw CitationPolicy.stale }
            }
            let needsDrafts = registry.consultedDrafts || !documents.isEmpty
            guard !needsDrafts || drafts != nil else { throw DraftPolicy.unavailable }
            let evidence = Self(materials: materials, documents: documents, includeNotes: includeNotes,
                                registry: registry, journal: review?.page.journal, drafts: needsDrafts ? drafts : nil)
            try evidence.check(home: files.home)
            return evidence
        }
    }

    /// Material review compares the in-memory workspace against its journal.
    /// Recheck only the selected material files, one shared read per library.
    static func verifyMaterials(_ documents: [EntryKey: CitationDocument],
                                budget: Int = MeetingBriefSourceBudget.batch,
                                checkAccess: @Sendable () throws -> Void = {}) throws {
        try Task.checkCancellation()
        guard (.zero...MeetingBriefSourceBudget.batch).contains(budget) else { throw CitationPolicy.oversized }
        guard documents.allSatisfy({ $0.key == $0.value.id && $0.value.stable }) else { throw CitationPolicy.stale }
        let groups = Dictionary(grouping: documents.values, by: \.id.library)
        guard groups.count <= CitationPolicy.maxShelves else { throw CitationPolicy.oversized }
        var remaining = budget
        for (library, group) in groups {
            try Task.checkCancellation()
            guard let first = group.first, first.entry.library.root.isFileURL,
                  group.count <= CitationPolicy.maxDocuments else { throw CitationPolicy.stale }
            let ids = Set(group.map(\.id.document))
            for expected in group {
                try Task.checkCancellation()
                guard expected.entry.library.root == first.entry.library.root,
                      expected.entry.library.revision == first.entry.library.revision,
                      expected.entry.mode == first.entry.mode else { throw CitationPolicy.stale }
                do { try MeetingBriefSourceBudget.reserve(expected.entry, remaining: &remaining) }
                catch is Problem {
                    MeetingPolicy.log.warning("Briefing source verification exceeded the shared byte limit")
                    throw CitationPolicy.oversized
                }
            }
            try checkAccess()
            let disk: Library
            do {
                disk = try LibraryStore.loadSelection(at: first.entry.library.root, ids: ids,
                                                      expectedLibraryID: library)
            } catch {
                try Task.checkCancellation()
                try checkAccess()
                throw CitationPolicy.stale
            }
            try checkAccess()
            guard disk.id == library, disk.documents.count == ids.count,
                  Set(disk.documents.map(\.id)) == ids else { throw CitationPolicy.stale }
            for doc in disk.documents {
                try Task.checkCancellation()
                guard let expected = documents[EntryKey(library: library, document: doc.id)],
                      expected.matches(Entry(library: disk, mode: expected.entry.mode, doc: doc))
                else { throw CitationPolicy.stale }
            }
        }
    }

    /// Another workspace can replace a regular library without touching our
    /// local archives. Arm the selected roots before verifying the edition.
    /// An event retires it and never supplies a path for another read.
    @MainActor static func monitorMaterials(_ documents: [EntryKey: CitationDocument],
                                             checkAccess: @escaping @Sendable () throws -> Void) async throws {
        let roots = try await MaterialReviewPage.background {
            guard !documents.isEmpty else { throw CitationPolicy.invalid }
            var roots = [UUID: URL]()
            for (key, citation) in documents {
                try Task.checkCancellation()
                let root = citation.entry.library.root
                guard citation.id == key, citation.stable, root.isFileURL,
                      roots[key.library].map({ $0 == root }) ?? true else { throw CitationPolicy.stale }
                roots[key.library] = root
                guard roots.count <= CitationPolicy.maxShelves else { throw CitationPolicy.oversized }
            }
            try checkAccess()
            return Array(roots.values)
        }
        let (events, signal) = AsyncStream<Void>.makeStream()
        var watches = [MarkdownEventStream]()
        defer { watches.forEach { $0.stop() } }
        for root in roots {
            try Task.checkCancellation()
            guard let stream = MarkdownEventStream(root: root, signal: { signal.finish() })
            else { throw CitationPolicy.stale }
            watches.append(stream)
        }
        try await MaterialReviewPage.background {
            try verifyMaterials(documents, checkAccess: checkAccess)
        }
        var iterator = events.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
        throw CitationPolicy.stale
    }

    @MainActor func checkWindow(_ model: Workspace) throws {
        guard !documents.isEmpty else { return }
        guard let store = model.drafts, !store.items.contains(where: {
            documents[EntryKey(library: $0.libraryID, document: $0.documentID)] != nil
        }) else { throw CitationHandoff.blocked }
        for tab in model.editorTabs where documents[tab.key] != nil {
            guard !tab.needsDecision, !tab.pendingInput, !tab.closing, !tab.sourceChanged
            else { throw CitationHandoff.blocked }
        }
    }

    func check(home: URL) throws {
        try registry.check()
        try journal?.check(home: home)
        try drafts?.verifyArchiveSnapshot(in: home)
    }

    @MainActor func monitor(home: URL, checkAccess: @escaping @Sendable () throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            if !documents.isEmpty {
                group.addTask { try await Self.monitorMaterials(documents, checkAccess: checkAccess) }
            }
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
            if let journal { group.addTask { try await journal.monitor(home: home) } }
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
