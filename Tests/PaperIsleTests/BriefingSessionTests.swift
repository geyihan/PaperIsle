import Foundation
import IsleCore
import IsleStorage
import Testing
import os
@testable import PaperIsle

@MainActor
@Suite("会前简报的离线来源和权限", .serialized)
struct BriefingSessionTests {
    private typealias Session = BriefingSession

    private enum Sample {
        static let folder = OmniCatalog.Folder(id: "sample", name: "样本客户", parentID: nil)
        static let other = OmniCatalog.Folder(id: "another", name: folder.name, parentID: nil)
        static let selected = PlanFacet(id: ActionFixture.facet.id, path: [folder.name, ActionFixture.facet.name])
        static let sibling = PlanFacet(id: "sibling", path: selected.path)
        static let customer = OmniCustomerScope(folderID: folder.id, projectID: selected.id)
        static let branch = OmniCustomerScope(folderID: folder.id)
        static let malformed = Data("损坏的合成归档".utf8)
        static let decision = "保留样稿以供复核"
        static let task = "复核样稿"
        static let monitorTimeout = Duration.seconds(8)
        static let backup = "合成删除备份"
        static let checksPerLibrary = 2
        static let monitorAdmission = 1
        enum EventState: Sendable { case current, cancelAfterRead, cancelled }
        static let records = [selected, sibling].map { project in
            OmniPlanRecord(id: "review_" + project.id, title: task, project: project, tags: [],
                           planned: nil, due: nil, completed: nil, status: .open)
        }

        static func snapshot(moved: Bool = false) -> OmniSnapshot {
            let projects = [
                OmniCatalog.Project(id: selected.id, name: selected.name,
                                    folderID: moved ? other.id : folder.id, status: .active),
                OmniCatalog.Project(id: sibling.id, name: sibling.name, folderID: folder.id, status: .active)
            ]
            let metadata = ActionFixture.catalog(records.map { ActionFixture.item($0.id) })
            let catalog = OmniCatalog(folders: [folder, other], projects: projects, taskIDs: metadata.taskIDs,
                parents: [:], tags: [], plannedDates: [:], displayOnly: [],
                completionStates: metadata.completionStates, taskMeta: metadata.taskMeta)
            return OmniSnapshot(items: records, catalog: catalog)
        }
    }

    private func expectInvalidation(_ watch: Task<Void, Error>) async {
        let deadline = Task {
            try await Task.sleep(for: Sample.monitorTimeout)
            watch.cancel()
        }
        defer { deadline.cancel(); watch.cancel() }
        await #expect(throws: Problem.self) { try await watch.value }
    }

    private func isolated(_ body: (Workspace, Entry, Date) async throws -> Void) async throws {
        try await SOPFixture.run { model, entry in
            let store = model.plans
            try store.mergeSnapshot(Sample.snapshot(), links: [])
            try store.setProjectDocument(entry.id, projectID: Sample.selected.id, linked: true, version: store.generation)
            let sync = try #require(store.lastSync)
            let prior = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -PlanPolicy.weekDays, to: sync))
            try await body(model, entry, PlanPolicy.calendar.startOfDay(for: prior))
        }
    }

    @Test func planOnlyIgnoresUnselectedArchivesAndCannotOpenTheirSources() async throws {
        try await isolated { model, entry, since in
            let home = model.files.home, generation = model.plans.generation, now = Date()
            let materials = try LocalArchiveFile<MaterialReviewPolicy>(home: home)
            let notes = try LocalArchiveFile<MeetingActionLedgerPolicy>(home: home)
            try materials.publish(Sample.malformed, replacing: nil)
            await #expect(throws: (any Error).self) {
                try await Session.load(model, customer: Sample.customer, since: since, includeMaterials: true)
            }
            let notesOnly = try await Session.load(model, customer: Sample.customer, since: since, includeNotes: true)
            #expect(notesOnly.materials == nil && notesOnly.sources?.rows.isEmpty == true)
            try notes.publish(Sample.malformed, replacing: nil)
            await #expect(throws: (any Error).self) {
                try await Session.load(model, customer: Sample.customer, since: since, includeNotes: true)
            }
            let page = try await Session.load(model, customer: Sample.customer, since: since, now: now)
            try page.check(model)
            #expect(page.current(model) && page.customer == Sample.customer)
            #expect(page.projectIDs == [Sample.selected.id] && !page.label.isEmpty)
            let pending = try #require(page.briefing.sections.first { $0.kind == .pending })
            #expect(pending.rows.compactMap { $0.item.project?.id } == [Sample.selected.id])
            #expect(page.since == since && page.now == now && page.lastSync == model.plans.lastSync)
            #expect(page.materials == nil && page.sources == nil)
            await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
            #expect(try materials.read() == Sample.malformed)
            #expect(try notes.read() == Sample.malformed)
            #expect(model.plans.generation == generation && model.omniRefresh.reading == nil && !model.omniWrites.busy)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }

    @Test(arguments: [true, false])
    func fixedProjectCannotFallBackToItsNamesake(moved: Bool) async throws {
        try await isolated { model, _, since in
            let store = model.plans
            let page = try await Session.load(model, customer: Sample.customer, since: since)
            if moved {
                try store.mergeSnapshot(Sample.snapshot(moved: true), links: [])
            } else {
                var preferences = store.preferences
                preferences.workScope = .init(excludedProjects: [Sample.selected.id])
                try store.configure(preferences)
            }
            #expect(!page.current(model))
            #expect(throws: Problem.self) { try page.check(model) }
            let queried = OSAllocatedUnfairLock(initialState: false)
            await #expect(throws: Problem.self) {
                try await Session.load(model, customer: Sample.customer, since: since, checkGrant: {},
                                       verifyEvent: { queried.withLock { $0 = true } })
            }
            #expect(!queried.withLock { $0 })
            let branch = try await Session.load(model, customer: Sample.branch, since: since, includeMaterials: true)
            #expect(branch.projectIDs == [Sample.sibling.id])
            let pending = try #require(branch.briefing.sections.first { $0.kind == .pending })
            #expect(pending.rows.compactMap { $0.item.project?.id } == [Sample.sibling.id])
            #expect(branch.materials?.rows.isEmpty == true)
        }
    }

    @Test func onlySelectedMaterialsArePreviewableAndTrackJournalChanges() async throws {
        try await isolated { model, entry, since in
            let home = model.files.home
            let other = OmniCustomerScope(folderID: Sample.folder.id, projectID: Sample.sibling.id)
            let sibling = try await Session.load(model, customer: other, since: since, includeMaterials: true)
            #expect(sibling.materials?.rows.isEmpty == true)
            await #expect(throws: Problem.self) { try await sibling.preview(entry.id, in: model) }
            let plan = try await Session.load(model, customer: Sample.customer, since: since)
            let page = try await Session.load(model, customer: Sample.customer, since: since, includeMaterials: true)
            let rows = try #require(page.materials?.rows)
            #expect(rows.map(\.key) == [entry.id] && rows.first?.state == .untracked)
            let preview = try await page.preview(entry.id, in: model)
            #expect(preview.id == entry.id && preview.doc == entry.doc)
            let journal = try MaterialReviewJournal(home: home)
            let link = MaterialReviewIndex.Link(owner: .project(Sample.selected.id), role: .project, key: entry.id)
            try journal.publish(journal.prepare(.confirm(link, entry, keepText: false)), home: home)
            try plan.check(model)
            #expect(throws: Problem.self) { try page.check(model) }
            await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
            let refreshed = try await Session.load(model, customer: Sample.customer, since: since, includeMaterials: true)
            #expect(refreshed.materials?.rows.first?.state == .current)
        }
    }

    @Test func registeredNotesRequireExplicitSelectionAndExclusiveProjectOwnership() async throws {
        try await isolated { model, entry, since in
            let event = try MeetingFixture.row(MeetingFixture.start)
            var note = try MeetingNote(event, library: entry.library, folder: nil)
            let draft = try #require(note.draft)
            let body = [MeetingNotePolicy.result, Sample.decision].joined(separator: MeetingNotePolicy.paragraph)
            note.draft = .init(folder: draft.folder, destination: draft.destination, title: draft.title, body: body)
            let book = try MeetingBook(home: model.files.home).publish(note)
            _ = try await book.save(event, library: entry.library.id, folder: nil, model: model, verify: {})
            let store = model.plans
            try store.setProjectDocument(note.key, projectID: Sample.selected.id, linked: true, version: store.generation)
            @MainActor func load(notes: Bool) async throws -> Session {
                try await Session.load(model, customer: Sample.customer, since: since,
                                       includeMaterials: true, includeNotes: notes)
            }
            let materials = try await load(notes: false)
            #expect(materials.materials?.rows.map(\.id) == [entry.id] && materials.sources == nil)
            await #expect(throws: Problem.self) { try await materials.preview(note.key, in: model) }
            let both = try await load(notes: true)
            #expect(both.materials?.rows.map(\.id) == [entry.id])
            let source = try #require(both.sources?.rows.first)
            #expect(source.id == note.key && source.occurrence == event.id)
            #expect(source.decisions.map(\.text) == [Sample.decision])
            let preview = try await both.preview(note.key, in: model)
            #expect(preview.id == note.key && preview.doc.body == body)
            let sameEvent = try await Session.load(model, customer: Sample.customer, since: since,
                includeMaterials: true, includeNotes: true, occurrence: event.id, checkGrant: {}, verifyEvent: {})
            #expect(sameEvent.sources?.rows.isEmpty == true && sameEvent.materials?.rows.map(\.id) == [entry.id])
            await #expect(throws: Problem.self) { try await sameEvent.preview(note.key, in: model) }
            try store.setProjectDocument(note.key, projectID: Sample.sibling.id, linked: true, version: store.generation)
            #expect(!both.current(model))
            let shared = try await load(notes: true)
            #expect(shared.sources?.rows.isEmpty == true && shared.materials?.rows.map(\.id) == [entry.id])
            await #expect(throws: Problem.self) { try await shared.preview(note.key, in: model) }
        }
    }

    @Test func changesOnDiskBlockOpeningAnEarlierEdition() async throws {
        try await isolated { model, entry, since in
            let page = try await Session.load(model, customer: Sample.customer, since: since, includeMaterials: true)
            var revised = entry.doc
            revised.body = Sample.decision
            let saved = try LibraryStore.save(revised, in: entry.library)
            await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
            // The archive and workspace still point at the original revision.
            // A monitor starting after the edit must reject that edition too.
            try #require(model.materialEntry(entry.id)?.library.revision == entry.library.revision)
            await expectInvalidation(Task { try await page.monitor(model) })
            #expect(!page.current(model))
            #expect(try LibraryStore.load(at: entry.library.root).revision == saved.revision)
        }
    }

    @Test func removingTheLastDraftInvalidatesAnEmptyHistory() async throws {
        try await isolated { model, entry, since in
            let meeting = try MeetingFixture.row(MeetingFixture.start)
            let note = try MeetingNote(meeting, library: entry.library, folder: nil)
            let book = try MeetingBook(home: model.files.home).publish(note)
            _ = try await book.save(meeting, library: entry.library.id, folder: nil, model: model, verify: {})
            let store = model.plans
            try store.setProjectDocument(note.key, projectID: Sample.selected.id, linked: true, version: store.generation)
            let saved = try #require(model.materialEntry(note.key))
            let draft = try DraftRecord(id: UUID(), library: saved.library, original: saved.doc, existing: true,
                                        folderID: nil, title: saved.doc.title, body: Sample.decision,
                                        tags: String(), attributes: [], fileNames: [], removedNames: [])
            try await model.replaceDraft(nil, with: draft)
            let empty = try await Session.load(model, customer: Sample.customer, since: since, includeNotes: true)
            #expect(empty.sources?.rows.isEmpty == true)
            try empty.check(model)
            try await model.replaceDraft(draft, with: nil)
            #expect(throws: Problem.self) { try empty.check(model) }
            await expectInvalidation(Task { try await empty.monitor(model) })
            #expect(!empty.current(model))
            let refreshed = try await Session.load(model, customer: Sample.customer, since: since, includeNotes: true)
            #expect(refreshed.sources?.rows.map(\.id) == [note.key])
        }
    }

    @Test func removalAfterReadRetiresTheSelectedLibraryWithoutRefresh() async throws {
        try await isolated { model, entry, _ in
            let backup = model.files.home.appending(path: Sample.backup, directoryHint: .isDirectory)
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let removed = OSAllocatedUnfairLock(initialState: false)
            let watch = Task {
                try await BriefingEvidence.monitorMaterials([entry.id: CitationDocument(entry: entry)]) {
                    let count = calls.withLock { value in value += 1; return value }
                    // Mutate only after loadSelection returned. The just-read
                    // edition still matches, so only the stream can retire it.
                    if count == Sample.monitorAdmission + Sample.checksPerLibrary {
                        _ = try LibraryStore.remove(entry.doc, from: entry.library, backupAt: backup)
                        removed.withLock { $0 = true }
                    }
                }
            }
            await expectInvalidation(watch)
            #expect(removed.withLock { $0 })
            let persisted = try LibraryStore.load(at: entry.library.root)
            #expect(persisted.documents.isEmpty)
            #expect(model.materialEntry(entry.id)?.doc == entry.doc)
        }
    }

    @Test func perLibraryGrantIsCheckedOnBothSidesOfEachRead() async throws {
        try await isolated { model, entry, _ in
            let root = model.files.home.appending(path: Sample.other.id, directoryHint: .isDirectory)
            let seed = try LibraryStore.create(at: root, name: Sample.other.name)
            let shared = try LibraryStore.save(entry.doc, in: seed)
            let doc = try #require(shared.documents.first)
            let other = Entry(library: shared, mode: .readOnly, doc: doc)
            let documents = [entry.id: CitationDocument(entry: entry), other.id: CitationDocument(entry: other)]
            let checks = OSAllocatedUnfairLock(initialState: Int.zero)
            try BriefingEvidence.verifyMaterials(documents) { checks.withLock { $0 += 1 } }
            #expect(checks.withLock { $0 } == documents.count * Sample.checksPerLibrary)
            let grant = OSAllocatedUnfairLock(initialState: true)
            #expect(throws: Problem.self) {
                try BriefingEvidence.verifyMaterials(documents) {
                    guard grant.withLock({ value in defer { value = false }; return value }) else {
                        throw ExtensionPreferences.unavailable
                    }
                }
            }
        }
    }

    @Test func externalRevocationStopsCurrentAndFuturePreviews() async throws {
        try await isolated { model, entry, since in
            let page = try await Session.load(model, customer: Sample.customer, since: since, includeMaterials: true)
            var settings = try LocalState.read(from: model.files.settings)
            settings.extensions?.set(.omniFocus, enabled: false)
            try settings.save(to: model.files.settings)
            #expect(throws: Problem.self) { try page.check(model) }
            await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
            await #expect(throws: Problem.self) { try await Session.load(model, customer: Sample.customer, since: since) }
        }
    }

    @Test func deniedCalendarNeverQueriesTheEventAndRevocationInvalidatesThePage() async throws {
        try await isolated { model, _, since in
            let granted = OSAllocatedUnfairLock(initialState: false)
            let queried = OSAllocatedUnfairLock(initialState: false)
            @MainActor func load() async throws -> Session {
                try await Session.load(model, customer: Sample.customer, since: since, checkGrant: {
                    guard granted.withLock({ $0 }) else { throw MeetingPolicy.unavailable }
                }, verifyEvent: { queried.withLock { $0 = true } })
            }
            await #expect(throws: Problem.self) { try await load() }
            #expect(!queried.withLock { $0 })
            granted.withLock { $0 = true }
            let page = try await load()
            #expect(queried.withLock { $0 } && page.current(model))
            granted.withLock { $0 = false }
            #expect(!page.current(model))
            #expect(throws: Problem.self) { try page.check(model) }
        }
    }

    @Test(arguments: [true, false])
    func cancellationAfterTheFirstEventReadBlocksHandoff(duringPreview: Bool) async throws {
        try await isolated { model, entry, since in
            let meeting = try MeetingFixture.row(MeetingFixture.start)
            let state = OSAllocatedUnfairLock(initialState: Sample.EventState.current)
            @MainActor func load() async throws -> Session {
                try await Session.load(model, customer: Sample.customer, since: since, includeMaterials: true,
                                       occurrence: meeting.id, checkGrant: {}, verifyEvent: {
                    try state.withLock { event in
                        switch event {
                        case .current: break
                        case .cancelAfterRead: event = .cancelled
                        case .cancelled: throw MeetingPolicy.unavailable
                        }
                    }
                })
            }
            if duringPreview {
                let page = try await load()
                state.withLock { $0 = .cancelAfterRead }
                await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
            } else {
                state.withLock { $0 = .cancelAfterRead }
                await #expect(throws: Problem.self) { try await load() }
            }
            #expect(state.withLock { $0 == .cancelled })
        }
    }
}
