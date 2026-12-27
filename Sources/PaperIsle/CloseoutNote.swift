import Foundation
import Combine
import IsleCore
import IsleStorage
import OSLog

/// A saved report version determines a single local note identity. It never
/// grants permission to replace an existing document with the same UUID.
struct CloseoutSource: Sendable {
    let home: URL
    let destination: Mount
    let originalRevision: UUID
    let key: EntryKey
    let project: String
    let projectLabel: String
    let version: UUID
    let context: ReportContext
    let stamp: ReportSourceStamp
    let book: UUID
    let revision: ReportJournal.Revision
    let permit: OmniAutomation.Permit
    let authority: SOPAccess
    let references: [EntryKey: String]

    // This one local change advances the plan only. The approved report,
    // original access token, links and library scope stay fixed.
    @MainActor func afterLink(_ store: PlanStore) -> Self {
        var updated = ReportSourceStamp(plan: store.reportDigest, links: stamp.links)
        updated.libraries = stamp.libraries
        return Self(home: home, destination: destination, originalRevision: originalRevision,
                    key: key, project: project, projectLabel: projectLabel, version: store.generation,
                    context: context, stamp: updated.restricted(to: stamp.scope), book: book,
                    revision: revision, permit: permit, authority: authority, references: references)
    }

    @MainActor static func localShelf(_ model: Workspace) throws -> Shelf {
        let locals = model.shelves.filter { $0.mode == .local }
        guard locals.count == CloseoutUI.destinationCount, let local = locals.first,
              local.library.root.isFileURL, local.library.root.path == model.files.myLibrary.path
        else { throw CloseoutUI.unavailable }
        return local
    }

    @MainActor static func access(_ model: Workspace, version: UUID, permit: OmniAutomation.Permit) throws {
        guard model.companionEnabled, permit.current, model.omniRefresh.permit.identity == permit.identity,
              model.plans.generation == version,
              model.plans.issue == nil, model.omniRefresh.reading == nil, !model.omniRefresh.requiresRefresh,
              !model.omniWrites.busy, model.canSwitchEditor, model.drafts != nil else {
            throw CloseoutUI.unavailable
        }
    }

    @MainActor func checkLocalState(_ model: Workspace, saved: UUID?) throws -> Shelf {
        try Self.access(model, version: version, permit: permit)
        let local = try Self.localShelf(model)
        guard model.files.home == home, local.mount == destination,
              local.library.revision == (saved ?? originalRevision),
              context.zone == TimeZone.current.identifier, context.filter.projectID == project,
              model.editor(for: key) == nil, local.library.pendingIdentities[key.document] == nil,
              let drafts = model.drafts, !drafts.items.contains(where: {
                  $0.libraryID == key.library && $0.documentID == key.document
              }) else { throw CloseoutUI.unavailable }
        return local
    }

    @MainActor func check(_ model: Workspace, saved: UUID?) throws -> Shelf {
        let local = try checkLocalState(model, saved: saved)
        let store = model.plans
        guard let catalog = store.catalog, catalog.projects.contains(where: { $0.id == project }),
              try store.preferences.workScope.resolve(catalog: catalog).allowsProject(project)
        else { throw CloseoutUI.unavailable }
        var expected = stamp
        // A successful new note can advance one relevant library. Never
        // recapture the plan, customer, grants or other library revisions.
        if saved != nil, expected.libraries[local.id] != nil {
            expected.libraries[local.id] = try ReportSourceStamp.stamp(local)
        }
        try expected.check(store: store, shelves: model.shelves)
        if saved == nil {
            guard !local.library.missingReferences.contains(key.document),
                  !local.library.documents.contains(where: { $0.id == key.document }),
                  !store.projectDocuments.values.contains(where: { $0.contains(key) }),
                  !store.items.contains(where: { $0.documentKeys.contains(key) }) else { throw CloseoutUI.exists }
        }
        return local
    }

    /// Run outside the UI actor. Read only selected materials and, for an
    /// association, the exact saved note. Do not include document bodies in
    /// the generated report or pass them to an external process.
    func verifyFiles(shelves: [Shelf], note: Document? = nil) throws {
        try Task.checkCancellation()
        var groups = Dictionary(grouping: references.keys, by: \.library)
        if note != nil { groups[key.library, default: []].append(key) }
        for (libraryID, keys) in groups {
            try Task.checkCancellation()
            guard permit.current, let shelf = shelves.first(where: { $0.id == libraryID }),
                  shelf.library.root.isFileURL, keys.count <= Policy.maxTopics else { throw CloseoutUI.unavailable }
            let ids = Set(keys.map(\.document))
            try authority.check()
            let current = try LibraryStore.loadSelection(at: shelf.library.root, ids: ids, expectedLibraryID: libraryID)
            try authority.check()
            guard permit.current, current.id == libraryID, current.revision == shelf.library.revision else {
                throw CloseoutUI.unavailable
            }
            var remaining = ids
            for doc in current.documents where ids.contains(doc.id) {
                let entry = EntryKey(library: libraryID, document: doc.id)
                guard remaining.remove(doc.id) != nil, current.pendingIdentities[doc.id] == nil else {
                    throw CloseoutUI.unavailable
                }
                if entry == key, let note {
                    guard doc == note, doc.title.utf8.elementsEqual(note.title.utf8),
                          doc.body.utf8.elementsEqual(note.body.utf8)
                    else { throw CloseoutUI.unavailable }
                } else {
                    guard let title = references[entry], title.utf8.elementsEqual(doc.title.utf8) else {
                        throw CloseoutUI.unavailable
                    }
                }
            }
            guard remaining.isEmpty else { throw CloseoutUI.unavailable }
        }
        try verifyArchives()
    }

    func verifyArchives() throws {
        try authority.check()
        // The original entry was decoded and validated during preparation.
        // Compare its exact archive bytes without decoding the history again.
        let drafts = try DraftStore.load(home: home)
        guard let bytes = try LocalArchiveFile<ReportPolicy>(home: home, record: book).read(),
              ReportSourceStamp.digest(bytes) == revision.digest,
              !drafts.items.contains(where: { $0.libraryID == key.library && $0.documentID == key.document }),
              try ReportSourceStamp.digest(LocalArchiveFile<PlanArchivePolicy>(home: home).read()) == stamp.plan,
              try ReportSourceStamp.digest(LocalArchiveFile<TaskLinkArchivePolicy>(home: home).read()) == stamp.links,
              permit.current, context.zone == TimeZone.current.identifier else { throw CloseoutUI.unavailable }
    }
}

@MainActor
final class CloseoutSession: ObservableObject, Identifiable {
    private typealias UI = CloseoutUI

    struct Saved: Sendable {
        let document: Document
        let revision: UUID
    }

    let source: CloseoutSource
    let audience: DeliveryDraft.Audience
    let omissions: String?
    let initialTitle: String
    let initialBody: String
    @Published var title: String
    @Published var body: String
    @Published private(set) var busy = false
    @Published private(set) var saved: Saved?
    @Published private(set) var linkedSource: CloseoutSource?
    @Published private(set) var completion: CloseoutCompletionProposal?
    @Published private(set) var completionResult: CloseoutCompletionResult?
    var linked: Bool { linkedSource != nil }

    var edited: Bool {
        !title.utf8.elementsEqual(initialTitle.utf8) || !body.utf8.elementsEqual(initialBody.utf8)
    }

    private init(source: CloseoutSource, audience: DeliveryDraft.Audience, report: PlanReport,
                 date: Date, missing: Int, unavailable: Int) throws {
        self.source = source
        self.audience = audience
        self.omissions = UI.omissions(missing: missing, unavailable: unavailable)
        let title = UI.title + PlanReport.Format.separator + PlanReport.Format.date(date)
        let extended = report.body + PlanReport.Format.paragraph + UI.review
        let body = (try? MarkdownPolicy.validate(extended)) == nil ? report.body : extended
        try Self.validate(title: title, body: body)
        self.initialTitle = title
        self.initialBody = body
        self.title = title
        self.body = body
    }

    private static func validate(title: String, body: String) throws {
        do {
            try PlanPolicy.check(title, UI.name, limit: Policy.maxName)
            try MarkdownPolicy.validate(body)
        } catch { throw UI.invalidContents }
        guard !body.clean.isEmpty else { throw UI.empty }
    }

    /// Rebuild the approved audience on the original scope. Never use the
    /// stored comparison snapshot as a source of output text.
    static func prepare(input: DeliveryInput, draft: DeliveryDraft, approved: PlanReport,
                        book: ReportJournal, permit: OmniAutomation.Permit, model: Workspace) async throws -> CloseoutSession {
        try Task.checkCancellation()
        try CloseoutSource.access(model, version: input.version, permit: permit)
        try input.source.check(store: model.plans, shelves: model.shelves)
        let local = try CloseoutSource.localShelf(model)
        let shelves = model.shelves, home = model.files.home
        let authority = SOPAccess(model, customer: nil)
        guard input.context.kind == .project, let project = input.context.filter.projectID,
              let catalog = model.plans.catalog,
              book.current.source == input.source, book.current.context == input.context,
              book.current.content == .delivery(draft), book.current.composition == nil,
              input.context.zone == TimeZone.current.identifier else { throw UI.unavailable }
        let job = Task.detached(priority: .userInitiated) {
            try authority.check()
            let stored = try ReportArchive(home: home).read(book.id)
            guard stored.revision == book.revision, stored.current.id == book.current.id,
                  stored.current.context == input.context, stored.current.source == input.source,
                  stored.current.content == .delivery(draft), stored.current.composition == nil else { throw UI.unavailable }
            let label = OmniFacetList.projectLabel(project, in: try catalog.projectFacets(), required: true)
            let page = try input.load()
            let verified = try page.report(draft, asOf: input.opened)
            guard verified.markdown.utf8.elementsEqual(approved.markdown.utf8),
                  verified.title.utf8.elementsEqual(approved.title.utf8),
                  verified.body.utf8.elementsEqual(approved.body.utf8) else { throw UI.unavailable }
            var selected = [EntryKey: String]()
            let unavailable = page.materials.lazy.filter { $0.title == nil }.count
            for item in page.materials {
                guard let title = item.title else { continue }
                if draft.selection.materials.contains(item.id) { selected[item.id] = title }
            }
            guard selected.count == draft.selection.materials.count else { throw UI.unavailable }
            let source = CloseoutSource(home: home, destination: local.mount, originalRevision: local.library.revision,
                                        key: EntryKey(library: local.id, document: stored.current.id),
                                        project: project, projectLabel: label, version: input.version, context: input.context,
                                        stamp: input.source, book: book.id, revision: book.revision,
                                        permit: permit, authority: authority, references: selected)
            try source.verifyFiles(shelves: shelves)
            return (source, verified, page.missing, unavailable)
        }
        let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        try Task.checkCancellation()
        _ = try result.0.check(model, saved: nil)
        return try CloseoutSession(source: result.0, audience: draft.audience, report: result.1,
                                   date: input.opened, missing: result.2, unavailable: result.3)
    }

    private func verify(_ model: Workspace, saved: Saved?) async throws -> Shelf {
        try Task.checkCancellation()
        _ = try source.check(model, saved: saved?.revision)
        let shelves = model.shelves
        let job = Task.detached(priority: .userInitiated) { [source] in
            try source.verifyFiles(shelves: shelves, note: saved?.document)
        }
        try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        try Task.checkCancellation()
        return try source.check(model, saved: saved?.revision)
    }

    func save(in model: Workspace) async throws {
        guard !busy else { throw UI.unavailable }
        guard saved == nil else { return }
        busy = true
        defer { busy = false }
        try Self.validate(title: title, body: body)
        let note = Document(id: source.key.document, title: title, body: body)
        _ = try await verify(model, saved: nil)
        guard title.utf8.elementsEqual(note.title.utf8), body.utf8.elementsEqual(note.body.utf8)
        else { throw UI.unavailable }
        let revision = try await model.saveCloseout(note, source: source)
        // Storage assigns the modification date and resolves wiki links.
        guard let entry = model.materialEntry(source.key), entry.library.revision == revision else { throw Problem(UI.failed) }
        saved = Saved(document: entry.doc, revision: revision)
        ReportPolicy.log.info("Closeout note saved locally without project association")
    }

    func link(in model: Workspace) async throws {
        guard !busy, let saved else { throw UI.unavailable }
        guard !linked else { return }
        busy = true
        defer { busy = false }
        _ = try await verify(model, saved: saved)
        try model.plans.setProjectDocument(source.key, projectID: source.project, linked: true, version: source.version)
        linkedSource = source.afterLink(model.plans)
        ReportPolicy.log.info("Closeout note linked to local project")
    }

    func prepareCompletion(in model: Workspace) async throws -> CloseoutCompletionProposal {
        guard !busy, let saved, let linkedSource, completion == nil, completionResult == nil else {
            throw UI.completionBlocked
        }
        busy = true
        defer { busy = false }
        let proposal = try await CloseoutCompletionProposal.prepare(source: linkedSource, saved: saved, in: model)
        completion = proposal
        ReportPolicy.log.info("Closeout project ready for separate confirmation")
        return proposal
    }

    func cancelCompletion(_ id: UUID) {
        guard completion?.id == id else { return }
        completion = nil
    }

    func confirmCompletion(_ id: UUID, in model: Workspace, transport: OmniTaskWriter.Transport? = nil,
                           reader: OmniPlanReader = .init()) async throws {
        guard !busy, let proposal = completion, proposal.id == id, completionResult == nil,
              saved != nil, linkedSource?.version == proposal.proof.version else { throw UI.completionBlocked }
        busy = true
        completion = nil
        defer { busy = false }
        do {
            try await proposal.proof.preflight(in: model)
            try await proposal.change.run(model: model, version: proposal.proof.version, permit: source.permit,
                                          closeout: proposal.proof, transport: transport, reader: reader)
            guard !model.omniRefresh.requiresRefresh else { throw OmniSafety.unknown }
            completionResult = .verified
            ReportPolicy.log.info("Closeout project completion verified")
        } catch {
            if (error as? Problem)?.message == OmniSafety.unknown.message {
                completionResult = .unknown
                ReportPolicy.log.warning("Closeout project outcome unverified, retained note and association")
            } else {
                ReportPolicy.log.info("Closeout project update withheld, retained note and association")
            }
            throw error
        }
    }
}
