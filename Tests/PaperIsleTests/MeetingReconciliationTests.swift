import Foundation
import Combine
import IsleCore
import IsleStorage
import os
import Testing
@testable import PaperIsle

@Suite("会议行动项核对与恢复")
struct MeetingReconciliationTests {
    private typealias Index = MeetingReconciliation.Index
    private typealias Binding = MeetingActionBinding
    private typealias Ledger = MeetingActionLedger
    private typealias Locator = MeetingActionLocator

    private enum Sample {
        static let title = "复核样稿", other = "登记样稿", revised = "复核修订稿"
        static let body = [MeetingNotePolicy.actions, "- [ ] " + title, "- [ ] " + other].joined(separator: "\n")
        static let remaining = [MeetingNotePolicy.actions, "- [ ] " + other].joined(separator: "\n")
        static let edited = [MeetingNotePolicy.discussion, "- [ ] " + title, MeetingNotePolicy.actions,
                             "- [ ] " + revised, "- [ ] " + revised, "- [ ] " + other].joined(separator: "\n")
        static let remote = "sample-task", different = "different-task"
        static let history = remote + ".1"
        static let repeated = body + "\n- [ ] " + other
        static let customer = "sample-folder", sibling = "other-folder", folderName = "样本目录"
        static let project = PlanFacet(id: "sample-project", path: [folderName, "样本项目"])
        static let received = MeetingFixture.start, earlier = ActionFixture.now

        static func catalog(folder: String = customer, repeating: Bool = false, empty: Bool = false) -> OmniCatalog {
            var target = OmniCatalog.Project(id: project.id, name: project.name, folderID: folder, status: .active)
            target.revisionDate = received
            target.repeating = false
            let folders = [customer, sibling].map { OmniCatalog.Folder(id: $0, name: folderName, parentID: nil) }
            let state = OmniCatalog.CompletionState(repeating: repeating, past: false, modified: nil)
            return OmniCatalog(folders: folders, projects: [target], taskIDs: empty ? [] : [remote], parents: [:],
                               tags: [], plannedDates: [:], displayOnly: [], completionStates: empty ? [:] : [remote: state],
                               taskMeta: empty ? [:] : [remote: .init()])
        }
    }

    private struct Fixture {
        let key = EntryKey(library: UUID(), document: UUID())
        let occurrence: String
        let first: Locator.Row
        let last: Locator.Row
        let linkID = UUID()

        init() throws {
            occurrence = try MeetingFixture.row(MeetingFixture.start).id
            let rows = try Locator.parse(Sample.body)
            first = try #require(rows.first)
            last = try #require(rows.last)
        }

        func local(_ item: PlanItem, at row: Locator.Row, reserved: Bool = false) -> Binding {
            Binding(occurrence: occurrence, key: key, anchor: row.anchor, task: .local(id: item.id),
                    reviewIdentity: reserved ? nil : item.reviewIdentity, state: reserved ? .reserved : .bound)
        }

        func remote(receipt: Bool = false, identity: UUID? = nil) -> Binding {
            Binding(occurrence: occurrence, key: key, anchor: first.anchor,
                    task: .remote(linkID: linkID, remoteID: receipt ? Sample.remote : nil),
                    reviewIdentity: identity, state: receipt ? .bound : .reserved)
        }

        func link(id: UUID? = nil, source: EntryKey? = nil, remoteID: String? = Sample.remote) -> TaskLink {
            TaskLink(id: id ?? linkID, key: source ?? key, anchor: nil, title: Sample.title, created: Sample.earlier,
                     remoteID: remoteID, status: remoteID == nil ? nil : .open,
                     checked: remoteID == nil ? nil : Sample.received)
        }

        func task(project: PlanFacet? = nil) -> PlanItem {
            PlanItem(title: Sample.title, origin: .omniFocus, key: key, project: project, remoteID: Sample.remote)
        }

        func index(_ ledger: Ledger, items: [PlanItem], body: String = Sample.body, links: [TaskLink] = [],
                   catalog: OmniCatalog? = nil, work: PlanWorkScope = .init(),
                   sync: Date? = nil, enabled: Bool = true, hasPlanArchive: Bool = false) throws -> Index {
            try Index(ledger: ledger, key: key, occurrence: occurrence, body: body, items: items, links: links,
                      catalog: catalog, work: work, lastSync: sync, enabled: enabled, hasPlanArchive: hasPlanArchive)
        }
    }

    private func isolated(_ run: (Fixture, Ledger) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try run(Fixture(), Ledger(home: home))
    }

    @MainActor @Test(arguments: [false, true])
    func cancellationAfterPublicationFinishesTheEditionUnlessAccessWasRevoked(revoke: Bool) async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row(MeetingFixture.start)
            let book = try await MeetingBook(home: model.files.home).save(meeting, library: source.id.library,
                folder: nil, model: model, verify: {})
            let key = try #require(book[meeting]?.key)
            let initial = try #require(model.materialEntry(key))
            var note = initial.doc
            note.body = Sample.body
            _ = try LibraryStore.save(note, in: initial.library)
            model.refresh()
            try await PDFPanelFixture.settle(PDFOriginalSession(), model)
            var ledger = try Ledger(home: book.home)
            for row in try Locator.parse(Sample.body) {
                let item = PlanItem(title: row.title, status: .done, completed: Sample.earlier, key: key)
                try model.plans.save(item, replacing: nil)
                ledger = try ledger.insert(Binding(occurrence: meeting.id, key: key, anchor: row.anchor,
                    task: .local(id: item.id), reviewIdentity: item.reviewIdentity, state: .bound))
            }
            let first = try #require(ledger.rows.first)
            let revoked = OSAllocatedUnfairLock(initialState: false)
            let page = try await MeetingReconciliation.load(model: model, key: key, meeting: meeting, book: book,
                checkGrant: {
                    if revoked.withLock({ $0 }) { throw MeetingPolicy.unavailable }
                }, verifyEvent: {})
            let patch = try page.preview(first.id)
            let job = Task { @MainActor in try await page.writeCheckbox(first.id, model: model) }
            // @Published notifies synchronously as the writer's result reaches
            // the workspace, before writeCheckbox starts refreshing the ledger.
            let observation = model.$shelves.sink { shelves in
                guard let shelf = shelves.first(where: { $0.id == key.library }),
                      shelf.library.documents.first(where: { $0.id == key.document })?.body == patch.body else { return }
                revoked.withLock { $0 = revoke }
                job.cancel()
            }
            defer { observation.cancel() }
            if revoke {
                do {
                    try await job.value
                    Issue.record("撤权后仍更新了行动项位置")
                } catch {
                    #expect((error as? Problem)?.message == MeetingReconciliation.partial.message)
                }
                try ledger.check()
            } else {
                try await job.value
                let updated = try Ledger(home: book.home)
                #expect(updated.rows.count == ledger.rows.count)
                for row in updated.rows { #expect(row.anchor == patch.anchors[row.id]) }
            }
            #expect(job.isCancelled)
            let disk = try LibraryStore.load(at: initial.library.root)
            #expect(disk.documents.first { $0.id == key.document }?.body == patch.body)
            #expect(try DocumentHistory.list(key, at: book.home).records.count == 1)
        }
    }

    @MainActor @Test func removingLastLocalTaskAndItsLineCanBeReconciledAfterReload() async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row(MeetingFixture.start)
            let book = try await MeetingBook(home: model.files.home).save(meeting, library: source.id.library,
                folder: nil, model: model, verify: {})
            let key = try #require(book[meeting]?.key)
            let entry = try #require(model.materialEntry(key))
            let item = PlanItem(title: Sample.title, key: key)
            let first = try #require(MeetingActions.parse(Sample.body).first)
            let creation = try MeetingCreation.reserve(meeting: meeting, key: key, body: Sample.body,
                action: first, task: .local(id: item.id), projectID: nil, store: model.plans, home: book.home)
            try model.plans.save(item, replacing: nil, verifyBeforeCommit: creation.check)
            try creation.commit(store: model.plans)
            try model.plans.remove(item)
            var note = entry.doc
            note.body = Sample.remaining
            _ = try LibraryStore.save(note, in: entry.library)
            model.refresh()
            try await PDFPanelFixture.settle(PDFOriginalSession(), model)
            model.plans.reload()
            let reloaded = try MeetingBook(home: book.home)
            let preview = try await MeetingActions.load(key, book: reloaded, meeting: meeting, model: model, verify: {})
            let other = try #require(preview.rows.first)
            let before = try Ledger(home: book.home)
            #expect(throws: Problem.self) {
                try MeetingCreation.availableAnchor(other, body: Sample.remaining, key: key, ledger: before)
            }
            let page = try await MeetingReconciliation.load(model: model, key: key, meeting: meeting, book: reloaded,
                                                            checkGrant: {}, verifyEvent: {})
            let row = try #require(page.rows.first)
            #expect(row.deletedLocal && row.canUnlink && row.location == .missing && row.choices.isEmpty)
            #expect(page.states[row.id]?.desiredChecked == nil)
            #expect(throws: Problem.self) { try page.preview(row.id) }
            let unchanged = model.plans.reviewRevisionCheck(), links = model.taskLinks.reviewRevisionCheck()
            try before.check()
            try await page.commit(.unlink(row.id), model: model)
            try unchanged()
            try links()
            #expect(model.materialEntry(key)?.doc.body == Sample.remaining)
            #expect(try Ledger(home: book.home).rows.isEmpty)
            _ = try await MeetingAdoption.load(preview: preview, action: other, meeting: meeting, book: reloaded,
                                               model: model)
            let proposal = MeetingSubmission(preview: preview, action: other, destination: .local,
                                             version: model.plans.generation)
            try await proposal.submit(meeting: meeting, book: reloaded, model: model, checkGrant: {}, verify: {})
            #expect(PlanStore(home: book.home).items.contains { $0.key == key && $0.title == Sample.other })
        }
    }

    @Test func deletedLocalUnlinkRequiresVerifiedIdentityAndConflictFreeArchives() throws {
        try isolated { sample, empty in
            let item = PlanItem(title: Sample.title, key: sample.key)
            let binding = sample.local(item, at: sample.first)
            let ledger = try empty.insert(binding)
            var wrong = item
            wrong.key = EntryKey(library: sample.key.library, document: UUID())
            let pages = [
                try sample.index(ledger, items: []),
                try sample.index(ledger, items: [wrong], hasPlanArchive: true),
                try sample.index(ledger, items: [PlanItem(title: item.title, key: sample.key)], hasPlanArchive: true),
                try sample.index(ledger, items: [], links: [sample.link(remoteID: nil)], hasPlanArchive: true),
                try sample.index(ledger, items: [], links: [sample.link(id: item.id)], hasPlanArchive: true),
                try sample.index(ledger, items: [], catalog: Sample.catalog(empty: true),
                                 work: .init(includedFolders: [Sample.customer]), hasPlanArchive: true)
            ]
            for page in pages {
                #expect(page.rows.first?.canUnlink == false)
                #expect(throws: Problem.self) { try page.apply(.unlink(binding.id)) }
            }
            let allowed = try sample.index(ledger, items: [], hasPlanArchive: true)
            #expect(throws: Problem.self) { try allowed.apply(.release(binding.id)) }
            #expect(throws: Problem.self) { try allowed.apply(.claim(binding.id)) }
            #expect(throws: Problem.self) { try allowed.apply(.unlink(binding.id)) { throw MeetingPolicy.unavailable } }
            try ledger.check()
            let remote = sample.remote(receipt: true, identity: UUID())
            let changed = try ledger.unlink(binding).insert(remote)
            let missing = try sample.index(changed, items: [], catalog: Sample.catalog(empty: true),
                                           sync: Sample.received, hasPlanArchive: true)
            #expect(throws: Problem.self) { try missing.apply(.unlink(remote.id)) }
            #expect(throws: Problem.self) { try allowed.apply(.unlink(binding.id)) }
            try changed.check()
        }
    }

    @Test func localReservationRequiresOriginalIdentityAndExplicitConfirmation() throws {
        try isolated { sample, empty in
            let item = PlanItem(title: Sample.title, key: sample.key)
            let pending = sample.local(item, at: sample.first, reserved: true)
            let ledger = try empty.insert(pending)
            let namesake = PlanItem(title: item.title, key: item.key)
            let wrong = try sample.index(ledger, items: [namesake])
            #expect(wrong.rows.first?.taskTitle == nil)
            #expect(throws: Problem.self) { try wrong.apply(.claim(pending.id)) }
            #expect(throws: Problem.self) { try wrong.apply(.release(pending.id)) }
            let page = try sample.index(Ledger(home: empty.home), items: [namesake, item])
            let row = try #require(page.rows.first)
            #expect(row.id == pending.id && row.line == sample.first.id && !row.remote)
            #expect(row.status == .claimable && row.location == .exact(sample.first))
            #expect(!row.canUnlink && row.choices.isEmpty)
            #expect(throws: Problem.self) { try page.apply(.unlink(row.id)) }
            #expect(throws: Problem.self) { try page.apply(.release(row.id)) }
            #expect(throws: Problem.self) { try page.apply(.relocate(row.id, line: sample.last.id)) }
            #expect(throws: Problem.self) { try page.apply(.claim(row.id)) { throw MeetingPolicy.unavailable } }
            try ledger.check()
            _ = try page.apply(.claim(row.id))
            var expected = pending
            expected.reviewIdentity = item.id
            expected.state = .bound
            #expect(throws: Problem.self) { try page.apply(.claim(row.id)) }
            #expect(try Ledger(home: empty.home).rows == [expected])
        }
    }

    @Test(arguments: [false, true])
    func onlyVerifiedOrphansCanBeReleased(remote: Bool) throws {
        try isolated { sample, empty in
            let local = PlanItem(title: Sample.title, key: sample.key)
            let record = remote ? sample.remote() : sample.local(local, at: sample.first, reserved: true)
            let ledger = try empty.insert(record)
            let catalog = Sample.catalog(empty: true)
            let namesake = PlanItem(title: Sample.title, key: sample.key)
            let pending = sample.link(id: UUID(), remoteID: nil)
            let blocked = [
                try sample.index(ledger, items: [namesake], catalog: catalog, sync: Sample.received),
                try sample.index(ledger, items: [], links: [pending], catalog: catalog, sync: Sample.received),
                try sample.index(ledger, items: [], catalog: catalog,
                                 work: .init(includedFolders: [Sample.customer]), sync: Sample.received)
            ]
            for page in blocked {
                #expect(throws: Problem.self) { try page.apply(.release(record.id)) }
            }
            if remote {
                let unresolved = [
                    try sample.index(ledger, items: [], catalog: catalog, sync: Sample.received, enabled: false),
                    try sample.index(ledger, items: [], catalog: catalog),
                    try sample.index(ledger, items: [], sync: Sample.received),
                    try sample.index(ledger, items: [], links: [sample.link(remoteID: nil)], catalog: catalog,
                                     sync: Sample.received),
                    try sample.index(ledger, items: [], links: [sample.link()], catalog: catalog, sync: Sample.received)
                ]
                for page in unresolved {
                    #expect(throws: Problem.self) { try page.apply(.release(record.id)) }
                }
            }
            let page = try sample.index(Ledger(home: empty.home), items: [], catalog: catalog, sync: Sample.received)
            let row = try #require(page.rows.first)
            #expect(row.status == .orphaned && !row.canUnlink && row.choices.isEmpty)
            #expect(throws: Problem.self) { try page.apply(.claim(row.id)) }
            #expect(throws: Problem.self) { try page.apply(.unlink(row.id)) }
            #expect(throws: Problem.self) { try page.apply(.release(row.id)) { throw MeetingPolicy.unavailable } }
            try ledger.check()
            _ = try page.apply(.release(row.id))
            #expect(throws: Problem.self) { try page.apply(.release(row.id)) }
            #expect(try Ledger(home: empty.home).rows.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func recoverOnlyFromCurrentLinkedSnapshot(receipt: Bool) throws {
        try isolated { sample, empty in
            let record = sample.remote(receipt: receipt)
            let ledger = try empty.insert(record)
            let item = sample.task(), link = sample.link(), catalog = Sample.catalog()
            for stale: Date? in [nil, Sample.earlier] {
                let page = try sample.index(ledger, items: [item], links: [link], catalog: catalog, sync: stale)
                #expect(page.rows.first?.status == .unsynced)
                #expect(throws: Problem.self) { try page.apply(.claim(record.id)) }
            }
            let current = try sample.index(Ledger(home: empty.home), items: [item], links: [link],
                                           catalog: catalog, sync: link.observedAt)
            let row = try #require(current.rows.first)
            #expect(row.remote && row.status == .claimable && row.taskTitle == item.title)
            #expect(!row.canUnlink && row.choices.isEmpty)
            #expect(throws: Problem.self) { try current.apply(.unlink(row.id)) }
            #expect(throws: Problem.self) { try current.apply(.release(row.id)) }
            try ledger.check()
            let recovered = try current.apply(.claim(row.id))
            var expected = record
            expected.state = .bound
            expected.task = .remote(linkID: link.id, remoteID: item.remoteID)
            expected.reviewIdentity = item.reviewIdentity
            #expect(try Ledger(home: empty.home).rows == [expected])
            let reopened = try sample.index(recovered, items: [item], links: [link], catalog: catalog,
                                            sync: Sample.received)
            #expect(reopened.rows.first?.status == .bound)
            #expect(throws: Problem.self) { try reopened.apply(.claim(row.id)) }
            try recovered.check()
        }
    }

    @Test func pendingCannotBorrowAnotherReceiptOrAnotherDocument() throws {
        try isolated { sample, empty in
            let record = sample.remote()
            let ledger = try empty.insert(record)
            let different = EntryKey(library: UUID(), document: sample.key.document)
            let item = sample.task()
            let cases: [[TaskLink]] = [[], [sample.link(remoteID: nil)], [sample.link(id: UUID())],
                                       [sample.link(source: different)], [sample.link(remoteID: Sample.different)]]
            for links in cases {
                let page = try sample.index(ledger, items: [item], links: links, catalog: Sample.catalog(),
                                            sync: Sample.received)
                let row = try #require(page.rows.first)
                #expect(!row.canUnlink && row.choices.isEmpty)
                #expect(throws: Problem.self) { try page.apply(.claim(record.id)) }
                #expect(throws: Problem.self) { try page.apply(.unlink(record.id)) }
            }
            var foreign = item
            foreign.key = different
            let mismatch = try sample.index(ledger, items: [foreign], links: [sample.link()],
                                            catalog: Sample.catalog(), sync: Sample.received)
            #expect(throws: Problem.self) { try mismatch.apply(.claim(record.id)) }
            try ledger.check()
        }
    }

    @Test func rolloverAndRepeatingTasksNeverInheritAnUnverifiedReceipt() throws {
        try isolated { sample, empty in
            let record = sample.remote(receipt: true)
            let ledger = try empty.insert(record)
            let item = sample.task()
            var legacy = Sample.catalog()
            legacy.completionStates = nil
            let unknown = try sample.index(ledger, items: [item], links: [sample.link()],
                                           catalog: legacy, sync: Sample.received)
            #expect(unknown.rows.first?.status == .unsynced)
            let missing = try sample.index(ledger, items: [], links: [sample.link()],
                                           catalog: Sample.catalog(empty: true), sync: Sample.received)
            #expect(missing.rows.first?.status == .missing)
            #expect(throws: Problem.self) { try unknown.apply(.claim(record.id)) }
            var next = item
            next.reviewID = UUID()
            for (candidate, catalog) in [(item, Sample.catalog(repeating: true)), (next, Sample.catalog())] {
                let page = try sample.index(ledger, items: [candidate], links: [sample.link()],
                                            catalog: catalog, sync: Sample.received)
                #expect(page.rows.first?.status == .replaced)
                #expect(throws: Problem.self) { try page.apply(.claim(record.id)) }
            }
            try ledger.check()
            var bound = record
            bound.reviewIdentity = item.reviewIdentity
            let linked = try ledger.update(bound, replacing: record)
            let changed = try sample.index(linked, items: [next], body: Sample.edited, links: [sample.link()],
                                           catalog: Sample.catalog(), sync: Sample.received)
            let row = try #require(changed.rows.first)
            #expect(row.status == .replaced && row.taskTitle == nil && row.choices.isEmpty)
            #expect(throws: Problem.self) { try changed.apply(.claim(row.id)) }
            try linked.check()
        }
    }

    @Test func movedInboxNeedsExplicitClaimAndCannotFollowAnUnauthorizedMove() throws {
        try isolated { sample, empty in
            let record = sample.remote(receipt: true)
            let ledger = try empty.insert(record)
            let item = sample.task(project: Sample.project)
            let page = try sample.index(ledger, items: [item], links: [sample.link()],
                                        catalog: Sample.catalog(), sync: Sample.received)
            let row = try #require(page.rows.first)
            #expect(row.status == .moved && row.project != nil && row.taskTitle == item.title)
            try ledger.check()
            let claimed = try page.apply(.claim(row.id))
            let saved = try #require(claimed[row.id])
            #expect(saved.projectID == Sample.project.id && saved.folderPath == [Sample.customer])
            #expect(saved.reviewIdentity == item.reviewIdentity)
            let excluded = PlanWorkScope(excludedProjects: [Sample.project.id])
            let denied = [
                try sample.index(claimed, items: [item], links: [sample.link()],
                                 catalog: Sample.catalog(folder: Sample.sibling), sync: Sample.received),
                try sample.index(claimed, items: [item], links: [sample.link()],
                                 catalog: Sample.catalog(), work: excluded, sync: Sample.received),
                try sample.index(claimed, items: [item], links: [sample.link()],
                                 catalog: Sample.catalog(), sync: Sample.received, enabled: false)
            ]
            for blocked in denied {
                let hidden = try #require(blocked.rows.first)
                #expect(hidden.status == .restricted && hidden.taskTitle == nil && hidden.project == nil)
                #expect(hidden.choices.isEmpty)
                #expect(throws: Problem.self) { try blocked.apply(.claim(row.id)) }
            }
            try claimed.check()
        }
    }

    @Test func provedHistoryAllowsRetiringOnlyTheOldBindingAfterItsLineWasRemoved() throws {
        try isolated { sample, empty in
            var current = sample.task()
            let previous = current.reviewIdentity
            current.reviewID = UUID()
            let past = PlanItem(reviewID: previous, title: Sample.title, origin: .omniFocus, status: .done,
                                completed: Sample.earlier, remoteID: Sample.history)
            let record = sample.remote(receipt: true, identity: previous)
            let ledger = try empty.insert(record)
            let items = [current, past]
            try WeekIdentities.validate(items)
            var catalog = ActionFixture.catalog(items)
            catalog.completionStates?[Sample.history] = .init(repeating: false, past: true, modified: nil)
            catalog.taskMeta?[Sample.history] = .init(availability: .completed)
            let page = try sample.index(ledger, items: items, body: Sample.remaining, links: [sample.link()],
                                        catalog: catalog, sync: Sample.received)
            let row = try #require(page.rows.first)
            #expect(row.status == .replaced && row.canUnlink && row.remoteUnlink == .historical)
            #expect(row.instance == previous && row.taskTitle == nil && row.choices.isEmpty)
            let states = try MeetingActionState.all(rows: page.rows, items: items, catalog: catalog)
            #expect(states[row.id]?.desiredChecked == nil)
            #expect(throws: Problem.self) { try page.apply(.claim(row.id)) }
            #expect(throws: Problem.self) { try page.apply(.relocate(row.id, line: sample.first.id)) }
            #expect(throws: Problem.self) { try page.apply(.unlink(row.id)) { throw MeetingPolicy.unavailable } }
            let other = try #require(MeetingActions.parse(Sample.remaining).first)
            #expect(throws: Problem.self) {
                try MeetingCreation.availableAnchor(other, body: Sample.remaining, key: sample.key, ledger: ledger)
            }
            let updated = try page.apply(.unlink(row.id))
            #expect(updated.rows.isEmpty)
            _ = try MeetingCreation.availableAnchor(other, body: Sample.remaining, key: sample.key, ledger: updated)
        }
    }

    @Test func oldLinkDeletionNeedsOriginalExecutionAndScopeEvenWhenReattached() throws {
        try isolated { sample, empty in
            let item = sample.task(project: Sample.project)
            var detached = item
            detached.key = nil
            var record = sample.remote(receipt: true, identity: item.reviewIdentity)
            record.projectID = Sample.project.id
            record.folderPath = [Sample.customer]
            record.customerID = Sample.customer
            let ledger = try empty.insert(record)
            let replacement = sample.link(id: UUID())
            let removed = try sample.index(ledger, items: [detached], catalog: Sample.catalog(), sync: Sample.received)
            let reattached = try sample.index(ledger, items: [item], links: [replacement],
                                              catalog: Sample.catalog(), sync: Sample.received)
            for page in [removed, reattached] {
                let row = try #require(page.rows.first)
                #expect(row.status == .missing && row.remoteUnlink == .detached && row.canUnlink)
                #expect(row.instance == record.reviewIdentity && row.taskTitle == nil && row.choices.isEmpty)
                #expect(throws: Problem.self) { try page.apply(.claim(row.id)) }
                #expect(throws: Problem.self) { try page.apply(.release(row.id)) }
            }
            var other = detached
            other.id = UUID()
            let denied = [
                try sample.index(ledger, items: [other], catalog: Sample.catalog(), sync: Sample.received),
                try sample.index(ledger, items: [detached], catalog: Sample.catalog()),
                try sample.index(ledger, items: [detached], catalog: Sample.catalog(folder: Sample.sibling),
                                 sync: Sample.received),
                try sample.index(ledger, items: [detached], catalog: Sample.catalog(),
                                 work: .init(excludedProjects: [Sample.project.id]), sync: Sample.received),
                try sample.index(ledger, items: [item], links: [replacement], catalog: Sample.catalog(),
                                 sync: Sample.earlier),
                try sample.index(ledger, items: [item], catalog: Sample.catalog(), sync: Sample.received)
            ]
            for page in denied {
                #expect(page.rows.first?.canUnlink == false)
                #expect(throws: Problem.self) { try page.apply(.unlink(record.id)) }
            }
            try ledger.check()
            #expect(try reattached.apply(.unlink(record.id)).rows.isEmpty)
        }
    }

    @Test func rebuiltCopyRequiresOriginalReceiptAndNoConflictingIdentity() throws {
        try isolated { sample, empty in
            let prior = sample.task(), current = sample.task(), link = sample.link()
            let record = sample.remote(receipt: true, identity: prior.reviewIdentity)
            let ledger = try empty.insert(record)
            let page = try sample.index(ledger, items: [current], links: [link], catalog: Sample.catalog(),
                                        sync: Sample.received)
            let row = try #require(page.rows.first)
            #expect(row.canUnlink && row.remoteUnlink == .refreshed && row.instance == prior.reviewIdentity)
            #expect(row.status == .replaced && row.taskTitle == nil && row.choices.isEmpty)
            #expect(throws: Problem.self) { try page.apply(.claim(row.id)) }
            let conflict = PlanItem(id: prior.reviewIdentity, title: Sample.title)
            let blocked = [
                try sample.index(ledger, items: [current, conflict], links: [link], catalog: Sample.catalog(),
                                 sync: Sample.received),
                try sample.index(ledger, items: [current], links: [sample.link(id: UUID())],
                                 catalog: Sample.catalog(), sync: Sample.received),
                try sample.index(ledger, items: [current], links: [link], catalog: Sample.catalog(),
                                 sync: Sample.earlier)
            ]
            for candidate in blocked {
                #expect(candidate.rows.first?.canUnlink == false)
                #expect(throws: Problem.self) { try candidate.apply(.unlink(row.id)) }
            }
            #expect(try page.apply(.unlink(row.id)).rows.isEmpty)
        }
    }

    @Test func localRegroupAllowsOnlyExplicitRemovalWithinBothScopes() throws {
        try isolated { sample, empty in
            let item = PlanItem(title: Sample.title, key: sample.key, project: Sample.project)
            let record = sample.local(item, at: sample.first)
            let ledger = try empty.insert(record)
            let catalog = Sample.catalog(empty: true)
            let page = try sample.index(ledger, items: [item], catalog: catalog)
            let row = try #require(page.rows.first)
            #expect(row.status == .moved && row.canUnlink && row.choices.isEmpty && !row.remote)
            #expect(throws: Problem.self) { try page.apply(.claim(row.id)) }
            for work in [PlanWorkScope(includedFolders: [Sample.customer]),
                         PlanWorkScope(excludedProjects: [Sample.project.id])] {
                let blocked = try sample.index(ledger, items: [item], catalog: catalog, work: work)
                #expect(blocked.rows.first?.canUnlink == false)
                #expect(throws: Problem.self) { try blocked.apply(.unlink(row.id)) }
            }
            #expect(try page.apply(.unlink(record.id)).rows.isEmpty)
        }
    }

    @Test func restrictedAmbiguousTitlesCannotBeClaimedByAnotherRelocation() throws {
        try isolated { sample, empty in
            let open = PlanItem(title: Sample.title, key: sample.key)
            let hidden = PlanItem(title: Sample.other, key: sample.key, project: Sample.project)
            let first = sample.local(open, at: sample.first)
            var second = sample.local(hidden, at: sample.last)
            second.projectID = Sample.project.id
            second.folderPath = [Sample.customer]
            let ledger = try empty.insert(first).insert(second)
            let page = try sample.index(ledger, items: [open, hidden], body: Sample.repeated,
                                        catalog: Sample.catalog(empty: true),
                                        work: .init(excludedProjects: [Sample.project.id]))
            let row = try #require(page.rows.first { $0.id == first.id })
            #expect(row.choices.map(\.id) == [sample.first.id])
            #expect(throws: Problem.self) { try page.apply(.relocate(row.id, line: sample.last.id)) }
            try ledger.check()
        }
    }

    @Test func relocationRequiresFreeCurrentActionLineAndUnlinkOnlyRemovesChosenNode() throws {
        try isolated { sample, empty in
            let item = PlanItem(title: Sample.title, key: sample.key)
            let other = PlanItem(title: Sample.other, key: sample.key)
            let actions = try Locator.parse(Sample.edited)
            let occupied = try #require(actions.last)
            let record = sample.local(item, at: sample.first)
            let kept = sample.local(other, at: occupied)
            let foreign = Binding(occurrence: try MeetingFixture.row(calendar: UUID().uuidString).id,
                                  key: EntryKey(library: sample.key.library, document: UUID()),
                                  anchor: record.anchor, task: .local(id: UUID()))
            let ledger = try empty.insert(record).insert(kept).insert(foreign)
            let page = try sample.index(ledger, items: [item, other], body: Sample.edited)
            #expect(Set(page.rows.map(\.id)) == [record.id, kept.id])
            let row = try #require(page.rows.first { $0.id == record.id })
            #expect(row.location == .missing && row.status == .bound && row.canUnlink)
            #expect(row.choices == actions.filter { $0.id != occupied.id })
            let chosen = try #require(row.choices.last)
            #expect(throws: Problem.self) { try page.apply(.unlink(foreign.id)) }
            for invalid in [Int.zero, sample.first.id, occupied.id, PlanPolicy.maxMarkdownLine + 1] {
                #expect(throws: Problem.self) { try page.apply(.relocate(row.id, line: invalid)) }
            }
            #expect(throws: Problem.self) { try page.apply(.relocate(kept.id, line: chosen.id)) }
            #expect(throws: Problem.self) {
                try page.apply(.relocate(row.id, line: chosen.id)) { throw MeetingPolicy.unavailable }
            }
            try ledger.check()
            let updated = try page.apply(.relocate(row.id, line: chosen.id))
            var moved = record
            moved.anchor = chosen.anchor
            #expect(updated.rows == [moved, kept, foreign])
            #expect(throws: Problem.self) { try page.apply(.unlink(kept.id)) }
            let refreshed = try sample.index(updated, items: [item, other], body: Sample.edited)
            #expect(refreshed.rows.first { $0.id == row.id }?.location == .exact(chosen))
            #expect(throws: Problem.self) { try refreshed.apply(.unlink(row.id)) { throw MeetingPolicy.unavailable } }
            try updated.check()
            _ = try refreshed.apply(.unlink(row.id))
            #expect(try Ledger(home: empty.home).rows == [kept, foreign])
        }
    }
}
