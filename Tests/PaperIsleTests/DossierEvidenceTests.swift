import Foundation
import IsleCore
import IsleStorage
import Testing
import os
@testable import PaperIsle

@Suite("项目档案的资料与纪要出处")
struct DossierEvidenceTests {
    private typealias Evidence = ProjectDossierDecisions
    private typealias Note = MeetingNotePolicy

    private enum Sample {
        static let library = "合成档案库", title = Note.header + "样稿核对"
        static let folder = OmniCatalog.Folder(id: "branch", name: "示例客户", parentID: nil)
        static let project = PlanFacet(id: "selected", path: [folder.name, "同名项目"])
        static let sibling = PlanFacet(id: "sibling", path: project.path)
        static let root = ActionFixture.facet, remote = "sample-action"
        static let catalog = OmniCatalog(folders: [folder], projects: [project, sibling, root].map {
            OmniCatalog.Project(id: $0.id, name: $0.name, folderID: $0 == root ? nil : folder.id, status: .active)
        }, taskIDs: [], parents: [:])
        static let discussion = "未采纳的方案", decision = "保留样稿 𠮷 e\u{301}", task = "复核样稿"
        static let prefix = [Note.discussion, discussion, Note.result]
        static let firstLine = 1, single = 1, newline = "\r\n"
        static let later = MeetingFixture.start.addingTimeInterval(TimeInterval(single))
        static let oversized = String(repeating: "稿", count: MeetingPolicy.fieldLimit + single)
        static let body = (prefix + [decision, Note.actions, MarkdownFormat.task.rawValue + task])
            .joined(separator: newline)
        static let day = PlanPolicy.calendar.startOfDay(for: MeetingFixture.start)

        static func completed(_ primary: EntryKey, _ supplement: EntryKey, in owner: PlanFacet) -> PlanItem {
            PlanItem(title: task, status: .done, completed: MeetingFixture.start, key: primary, project: owner,
                     materials: [TaskMaterial(key: supplement, anchor: nil)])
        }
    }

    private struct Fixture {
        let home: URL
        let note: MeetingNote
        let shelf: Shelf
        let material: EntryKey
        var keys: [EntryKey] { [material, note.key] }

        init(home: URL, saved: Bool, body: String) throws {
            self.home = home
            let base = try LibraryStore.create(at: home.appending(path: Sample.library), name: Sample.library)
            var record = try MeetingNote(MeetingFixture.row(), library: base, folder: nil)
            let book = try MeetingBook(home: home).publish(record)
            let original = Document(id: record.key.document, title: Sample.title, body: body)
            let copy = Document(title: original.title, body: original.body)
            let library = try LibraryStore.save(copy, in: LibraryStore.save(original, in: base))
            if saved {
                record.draft = nil
                _ = try book.publish(record)
            }
            note = record
            shelf = Shelf(library: library, mode: .readOnly)
            material = EntryKey(library: library.id, document: copy.id)
        }

        func page(_ documents: [String: [EntryKey]]? = nil, project: PlanFacet = Sample.project,
                  catalog: OmniCatalog = Sample.catalog, work: PlanWorkScope = .init(),
                  items: [PlanItem] = [], links: [TaskLink] = [], shelves: [Shelf]? = nil,
                  blocked: Set<UUID> = [], pending: Set<EntryKey> = [],
                  checkAccess: @Sendable () throws -> Void = {}) throws -> Evidence {
            let folder = project == Sample.root ? nil : Sample.folder.id
            let context = ReportContext(kind: .project, date: Sample.day, filter: .init(
                project: .project(project.id), folderID: folder, sources: folder == nil ? .omni : .all))
            let documents = documents ?? [project.id: keys], shelves = shelves ?? [shelf]
            let delivery = try ProjectDelivery(context: context, catalog: catalog, items: items, work: work,
                documents: documents[project.id] ?? [], shelves: shelves, now: MeetingFixture.start)
            return try Evidence(context: context, lastSync: MeetingFixture.start, delivery: delivery, home: home,
                catalog: catalog, work: work, documents: documents, items: items, links: links,
                shelves: shelves, blocked: blocked, pending: pending, checkAccess: checkAccess)
        }
    }

    private func isolated(saved: Bool = true, body: String = Sample.body, _ run: (Fixture) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try run(Fixture(home: home, saved: saved, body: body))
    }

    @Test func completedTasksSupplyPrimaryAndSupplementalDocumentsWithoutGuessingByTitle() throws {
        try isolated { f in
            for item in [Sample.completed(f.note.key, f.material, in: Sample.project),
                         Sample.completed(f.material, f.note.key, in: Sample.project)] {
                let page = try f.page([:], items: [item])
                #expect(page.materials.map(\.id) == [f.material])
                #expect(page.materials.first?.firstTask == item.title)
                #expect(Set(page.documents.keys) == Set(f.keys))
                #expect(page.unavailable == .zero)
                #expect(page.rows.map(\.id) == [f.note.key])
                let row = try #require(page.rows.first)
                #expect(row.occurrence == f.note.occurrence && row.projectIDs == [Sample.project.id])
                #expect(row.decisions == [MeetingBriefDecision(line: Sample.prefix.count + Sample.firstLine,
                                                              text: Sample.decision)])
                let source = try #require(f.shelf.library.documents.first { $0.id == f.note.key.document })
                #expect(row.modified == source.modified)
                #expect(row.citation.matches(Entry(library: f.shelf.library, mode: f.shelf.mode, doc: source)))
                try page.check()
            }
        }
    }

    @Test func namesakeOutsideWorkScopeStillInvalidatesSharedDocuments() throws {
        try isolated { f in
            let work = PlanWorkScope(excludedProjects: [Sample.sibling.id])
            let shared = [Sample.project.id: f.keys, Sample.sibling.id: f.keys]
            let outside = Sample.completed(f.material, f.note.key, in: Sample.sibling)
            let direct = try f.page(shared, work: work)
            let indirect = try f.page(work: work, items: [outside])
            for page in [direct, indirect] {
                #expect(page.materials.isEmpty && page.rows.isEmpty && page.documents.isEmpty)
                #expect(page.unavailable == f.keys.count)
            }
            #expect(try f.page(work: work).unavailable == .zero)
        }
    }

    @Test func malformedLinksOutsideTheSelectionInvalidateTheWholeOwnershipCheck() throws {
        try isolated { f in
            let oversized = Array(repeating: f.material, count: PlanArchivePolicy.maxProjectDocuments + Sample.single)
            let invalid: [[EntryKey]] = [[], [f.material, f.material], oversized]
            for keys in invalid {
                #expect(throws: Problem.self) {
                    try f.page([Sample.project.id: f.keys, Sample.sibling.id: keys])
                }
            }
            #expect(throws: Problem.self) { try f.page([Sample.project.id: f.keys, String(): f.keys]) }
        }
    }

    @Test func directRootProjectAssociationNeedsNoSyntheticCustomer() throws {
        try isolated { f in
            let page = try f.page(project: Sample.root)
            #expect(page.materials.map(\.id) == [f.material])
            #expect(page.rows.map(\.id) == [f.note.key])
            #expect(page.rows.first?.projectIDs == [Sample.root.id])
            #expect(page.unavailable == .zero && Set(page.documents.keys) == Set(f.keys))
            let shared = [Sample.root.id: f.keys, Sample.project.id: f.keys]
            #expect(try f.page(shared, project: Sample.root).documents.isEmpty)
            #expect(try f.page([:], project: Sample.root).documents.isEmpty)
        }
    }

    @Test func rootActionRequiresAnExplicitEmptyPathAndMatchingRemoteReceipt() throws {
        try isolated { f in
            var item = ActionFixture.item(Sample.remote)
            item.key = f.note.key
            let catalog = ActionFixture.catalog([item])
            let link = TaskLink(id: UUID(), key: f.note.key, anchor: nil, title: item.title, created: ActionFixture.now,
                                remoteID: Sample.remote, status: .open, checked: MeetingFixture.start)
            let anchor = try #require(MeetingActionLocator.parse(Sample.body).first).anchor
            let binding = MeetingActionBinding(occurrence: f.note.occurrence, key: f.note.key, anchor: anchor,
                task: .remote(linkID: link.id, remoteID: Sample.remote), projectID: Sample.root.id,
                reviewIdentity: item.reviewIdentity, state: .bound)
            let ledger = try MeetingActionLedger(home: f.home).insert(binding)
            let unknown = try f.page(project: Sample.root, catalog: catalog, items: [item], links: [link])
            #expect(unknown.rows.isEmpty && unknown.documents[f.note.key] == nil)
            var verified = binding
            verified.folderPath = []
            _ = try ledger.update(verified, replacing: binding)
            #expect(throws: Problem.self) { try unknown.check() }
            let resolved = try f.page(project: Sample.root, catalog: catalog, items: [item], links: [link])
            #expect(resolved.rows.map(\.id) == [f.note.key])
            #expect(try f.page(project: Sample.root, catalog: catalog, items: [item]).rows.isEmpty)

            var prior = link
            prior.checked = ActionFixture.now
            prior.status = .missing
            var next = item
            next.reviewID = UUID()
            let changed = try f.page(project: Sample.root, catalog: catalog, items: [next], links: [prior])
            #expect(changed.rows.isEmpty && changed.documents[f.note.key] == nil)
        }
    }

    @Test(arguments: [TaskLinkStatus.missing, .dropped, .completed])
    func restoredTaskRequiresANewerFullSync(_ status: TaskLinkStatus) throws {
        try isolated { f in
            var item = ActionFixture.item(Sample.remote)
            item.key = f.note.key
            let catalog = ActionFixture.catalog([item])
            var link = TaskLink(id: UUID(), key: f.note.key, anchor: nil, title: item.title, created: ActionFixture.now,
                                remoteID: Sample.remote, status: status, checked: ActionFixture.now)
            let restored = try f.page(project: Sample.root, catalog: catalog, items: [item], links: [link])
            #expect(restored.rows.map(\.id) == [f.note.key] && restored.unavailable == .zero)
            var cancelled = item
            cancelled.status = .cancelled
            let closed = try f.page(project: Sample.root, catalog: catalog, items: [cancelled], links: [link])
            #expect(closed.documents[f.note.key] == nil)
            for checked in [MeetingFixture.start, Sample.later] {
                link.checked = checked
                let conflict = try f.page(project: Sample.root, catalog: catalog, items: [item], links: [link])
                #expect(conflict.rows.isEmpty && conflict.documents[f.note.key] == nil)
                #expect(conflict.materials.map(\.id) == [f.material] && conflict.unavailable == Sample.single)
            }
        }
    }

    @Test func invalidConclusionsAreIsolatedWithoutExposingPartialNotes() throws {
        let excess = Array(repeating: Sample.decision, count: MeetingActionPolicy.limit + Sample.single)
        for lines in [[Sample.decision, Sample.oversized], excess] {
            let body = (Sample.prefix + lines).joined(separator: Sample.newline)
            #expect(throws: Problem.self) { try MeetingBriefSourceExtractor.decisions(in: body) }
            try isolated(body: body) { f in
                let result = try f.page()
                #expect(result.rows.isEmpty && result.unavailable == Sample.single)
                #expect(result.materials.map(\.id) == [f.material])
                #expect(Set(result.documents.keys) == [f.material])
                try result.check()
            }
        }
    }

    @Test func verifiedNoteWithoutDecisionsDoesNotBecomeAnUnavailableMaterial() throws {
        try isolated(body: Sample.prefix.joined(separator: Sample.newline)) { f in
            let result = try f.page()
            #expect(result.rows.isEmpty && result.unavailable == .zero)
            #expect(result.materials.map(\.id) == [f.material])
            #expect(Set(result.documents.keys) == [f.material])
        }
    }

    @Test func unfinishedRegistrationCannotFallThroughToMaterialsAndCompletionInvalidatesThePage() throws {
        try isolated(saved: false) { f in
            let page = try f.page()
            #expect(page.rows.isEmpty && page.materials.map(\.id) == [f.material])
            #expect(page.documents[f.note.key] == nil && page.unavailable == Sample.single)
            var saved = f.note
            saved.draft = nil
            _ = try MeetingBook(home: f.home).publish(saved)
            #expect(throws: Problem.self) { try page.check() }
            #expect(try f.page().rows.map(\.id) == [f.note.key])
        }
    }

    @Test func pendingInputAndArchivedDraftsCannotSupplyEvidence() throws {
        try isolated { f in
            let pending = try f.page(pending: Set(f.keys))
            #expect(pending.materials.isEmpty && pending.rows.isEmpty && pending.documents.isEmpty)
            #expect(pending.unavailable == f.keys.count)
            let library = f.shelf.library
            let source = try #require(library.documents.first { $0.id == f.note.key.document })
            let draft = try DraftRecord(id: UUID(), library: library, original: source, existing: true,
                folderID: nil, title: source.title, body: Sample.discussion, tags: String(), attributes: [],
                fileNames: [], removedNames: [])
            let archive = try DraftStore.load(home: f.home).saving(draft)
            let page = try f.page()
            #expect(page.rows.isEmpty && Set(page.documents.keys) == [f.material])
            try archive.verifyArchiveSnapshot(in: f.home)
        }
    }

    @Test func unavailableLibrariesNeverExposeCachedTitlesOrCitations() throws {
        try isolated { f in
            let example = Shelf(library: f.shelf.library, mode: .example)
            for page in try [f.page(shelves: []), f.page(shelves: [example]), f.page(blocked: [f.shelf.id])] {
                #expect(page.materials.isEmpty && page.rows.isEmpty && page.documents.isEmpty)
                #expect(page.unavailable == f.keys.count)
            }
        }
    }

    @Test func changedLibraryRevisionInvalidatesBothSourcesUntilReloaded() throws {
        try isolated { f in
            let library = f.shelf.library
            var changed = try #require(library.documents.first { $0.id == f.note.key.document })
            changed.body = changed.body.precomposedStringWithCanonicalMapping
            try #require(!changed.body.utf8.elementsEqual(Sample.body.utf8))
            let updated = try LibraryStore.save(changed, in: library)
            try #require(updated.revision != library.revision)
            let stale = try f.page()
            #expect(stale.documents.isEmpty && stale.rows.isEmpty && stale.materials.isEmpty)
            #expect(stale.unavailable == f.keys.count)
            let current = try f.page(shelves: [Shelf(library: updated, mode: f.shelf.mode)])
            let decision = try #require(current.rows.first?.decisions.first)
            #expect(decision.text.utf8.elementsEqual(Sample.decision.precomposedStringWithCanonicalMapping.utf8))
            #expect(Set(current.documents.keys) == Set(f.keys))
        }
    }

    @Test func revokedAccessStopsTheReadAndTheHandoff() throws {
        try isolated { f in
            let checks = OSAllocatedUnfairLock(initialState: Int.zero)
            _ = try f.page { checks.withLock { $0 += Sample.single } }
            let last = checks.withLock { $0 }
            try #require(last > Sample.single)
            for checkpoint in [Sample.single, last] {
                let remaining = OSAllocatedUnfairLock(initialState: checkpoint)
                #expect(throws: Problem.self) {
                    try f.page {
                        let allowed = remaining.withLock { count in
                            count -= Sample.single
                            return count > .zero
                        }
                        guard allowed else { throw CitationPolicy.stale }
                    }
                }
                #expect(remaining.withLock { $0 } == .zero)
            }
        }
    }
}
