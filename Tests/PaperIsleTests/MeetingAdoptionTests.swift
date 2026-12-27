import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("会议行动项认领已有任务", .serialized)
struct MeetingAdoptionTests {
    private enum Sample {
        static let title = "核对合成样本", other = "复核合成清单", original = "历史任务名称"
        static let body = [MeetingNotePolicy.actions, "- [ ] " + title, "- [ ] " + other].joined(separator: "\n")
        static let duplicate = body.replacingOccurrences(of: other, with: title)
        static let folder = "示例客户", projectName = "示例项目"
        static let customer = "sample-customer", outside = "other-customer"
        static let project = "sample-project", excluded = "other-project"
        static let target = "selected", peer = "namesake", unrelated = "outside"
        static let historical = target + ".1", child = "past-child"
        static let shift: TimeInterval = 60
        static let invalidIDs = ["", "bad/id", historical, String(repeating: "a", count: TaskLinkPolicy.maxID + 1)]

        // Both branches deliberately have the same customer, project and task display names.
        static func snapshot(history: Bool = false) -> OmniSnapshot {
            let folders = [customer, outside].map { OmniCatalog.Folder(id: $0, name: folder, parentID: nil) }
            let projects = [(project, customer), (excluded, outside)].map { id, parent in
                var row = OmniCatalog.Project(id: id, name: projectName, folderID: parent, status: .active)
                row.revisionDate = MeetingFixture.start
                return row
            }
            let ids = [peer, target, unrelated] + (history ? [historical, child] : [])
            let records = ids.map { id in
                OmniPlanRecord(id: id, title: title,
                    project: .init(id: id == unrelated ? excluded : project, path: [folder, projectName]),
                    tags: [], planned: nil, due: nil, completed: id == historical ? MeetingFixture.start : nil,
                    status: id == historical ? .completed : .open)
            }
            let states = ids.map { id in
                (id, OmniCatalog.CompletionState(repeating: id == target, past: id == historical, modified: nil))
            }
            return OmniSnapshot(items: records, catalog: .init(folders: folders, projects: projects,
                taskIDs: ids, parents: history ? [child: historical] : [:], tags: [], plannedDates: [:],
                displayOnly: [], completionStates: Dictionary(uniqueKeysWithValues: states)))
        }
    }

    @MainActor
    private struct Context {
        let model: Workspace
        let entry: Entry, other: Entry
        let meeting: Meeting, book: MeetingBook
        let preview: MeetingActions, action: MeetingActions.Action

        func load(_ row: MeetingActions.Action? = nil, customer: String? = nil,
                  project: String? = nil) async throws -> MeetingAdoption {
            try await MeetingAdoption.load(preview: preview, action: row ?? action, meeting: meeting, book: book,
                                           model: model, customerID: customer, projectID: project)
        }

        func item(_ id: String) throws -> PlanItem {
            try #require(model.plans.items.first { $0.remoteID == id })
        }
    }

    private func isolated(remote: Bool = true, body: String = Sample.body, _ test: (Context) async throws -> Void) async throws {
        try await CitationFixture.run(mounted: true) { model, _, source in
            let meeting = try MeetingFixture.row(MeetingFixture.start)
            let book = try await MeetingBook(home: model.files.home).save(meeting, library: source.id.library,
                folder: nil, model: model, verify: {})
            let key = try #require(book[meeting]?.key)
            let initial = try #require(model.materialEntry(key))
            var note = initial.doc
            note.body = body
            _ = try LibraryStore.save(note, in: initial.library)
            model.refresh()
            try await PDFPanelFixture.settle(PDFOriginalSession(), model)
            if remote {
                try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
                try model.plans.mergeSnapshot(Sample.snapshot(), links: [])
            }
            let preview = try await MeetingActions.load(key, book: book, meeting: meeting, model: model, verify: {})
            let action = try #require(preview.rows.first)
            let entry = try #require(model.materialEntry(key))
            let other = try #require(model.materialEntry(source.id))
            try await test(Context(model: model, entry: entry, other: other, meeting: meeting, book: book,
                                   preview: preview, action: action))
        }
    }

    @Test func explicitChoiceUsesTheCurrentInstanceAndOnlyChangesLocalLinks() async throws {
        try await isolated { input in
            let model = input.model, home = input.book.home
            try model.plans.mergeSnapshot(Sample.snapshot(history: true), links: [])
            let chosen = try input.item(Sample.target)
            try #require(chosen.reviewIdentity != chosen.id)
            let planUnchanged = model.plans.reviewRevisionCheck()
            for invalid in Sample.invalidIDs {
                await #expect(throws: Problem.self) { try await input.load(customer: invalid) }
                await #expect(throws: Problem.self) { try await input.load(project: invalid) }
            }
            await #expect(throws: Problem.self) {
                try await input.load(customer: Sample.customer, project: Sample.excluded)
            }
            let page = try await input.load(customer: Sample.customer, project: Sample.project)
            #expect(Set(page.items.compactMap(\.remoteID)) == [Sample.target, Sample.peer])
            try #require(page.items.contains(chosen))
            var forged = chosen
            forged.reviewID = UUID()
            for invalid in [forged, try input.item(Sample.unrelated), try input.item(Sample.historical),
                            try input.item(Sample.child)] {
                await #expect(throws: Problem.self) {
                    try await page.adopt(invalid, model: model, checkGrant: {}, verify: {})
                }
            }
            #expect(model.taskLinks.items.isEmpty)
            #expect(try MeetingActionLedger(home: home).rows.isEmpty)
            let saved = try await page.adopt(chosen, model: model, checkGrant: {}, verify: {})
            let reopened = PlanStore(home: home)
            let link = try #require(reopened.taskLinks.items.first)
            #expect(reopened.taskLinks.items == [link] && link.key == input.entry.id)
            #expect(link.remoteID == Sample.target && link.snapshotAt == model.plans.lastSync)
            #expect(reopened.items.filter { $0.key != nil }.map(\.id) == [chosen.id])
            #expect(saved.state == .bound && saved.key == input.entry.id && saved.occurrence == input.meeting.id)
            #expect(saved.task == .remote(linkID: link.id, remoteID: Sample.target))
            #expect(saved.reviewIdentity == chosen.reviewIdentity && saved.projectID == Sample.project)
            #expect(saved.customerID == Sample.customer && saved.folderPath == [Sample.customer])
            let source = try MeetingActionLocator.parse(input.entry.doc.body)
            #expect(saved.anchor == source.first?.anchor)
            #expect(try MeetingActionLedger(home: home).rows == [saved])
            let file = home.appending(path: MeetingActionLedgerPolicy.file)
            let archive = try String(contentsOf: file, encoding: .utf8)
            #expect(!archive.contains(Sample.title) && !archive.contains(Sample.other))
            try planUnchanged()
            try MeetingBook.verify(input.entry)
        }
    }

    @Test func reuseOnlyTheSameDocumentReceiptAndRejectASecondClaim() async throws {
        try await isolated { input in
            let model = input.model, home = input.book.home
            _ = try model.attachExistingTask(input.item(Sample.peer), to: input.other, version: model.plans.generation)
            // A legacy submission has a receipt but no snapshot timestamp or action ledger entry.
            let legacy = TaskLinkStore(home: home), id = UUID()
            try legacy.reserve(id: id, key: input.entry.id, anchor: nil, title: Sample.original)
            try legacy.bind(id: id, remoteID: Sample.target)
            model.plans.reload()
            // The plan predates the receipt. Only a subsequent import can
            // establish that this is the current instance for this link.
            let stale = try await input.load()
            #expect(!stale.items.contains { $0.remoteID == Sample.target })
            try model.plans.mergeSnapshot(Sample.snapshot(), links: model.taskLinks.items)
            let task = try input.item(Sample.target)
            let original = try #require(model.taskLinks.items.first { $0.remoteID == Sample.target })
            try #require(original.snapshotAt == nil && original.title != task.title)
            let linksUnchanged = model.taskLinks.reviewRevisionCheck()
            let page = try await input.load()
            #expect(!page.items.contains { $0.remoteID == Sample.peer })
            try #require(page.items.contains(task))
            let saved = try await page.adopt(task, model: model, checkGrant: {}, verify: {})
            #expect(saved.task == .remote(linkID: original.id, remoteID: original.remoteID))
            let second = try #require(input.preview.rows.last)
            try #require(second != input.action)
            let other = try input.item(Sample.unrelated)
            for (row, item) in [(input.action, other), (second, task)] {
                await #expect(throws: Problem.self) {
                    let next = try await input.load(row)
                    _ = try await next.adopt(item, model: model, checkGrant: {}, verify: {})
                }
            }
            try linksUnchanged()
            #expect(try MeetingActionLedger(home: home).rows == [saved])
        }
    }

    @Test func onlyPlansAlreadyLinkedToThisNoteAreAvailableOffline() async throws {
        try await isolated(remote: false) { input in
            let model = input.model
            let selected = PlanItem(title: Sample.original, key: input.entry.id, libraryName: input.entry.libraryName)
            for item in [selected, PlanItem(title: Sample.title, key: input.other.id), PlanItem(title: Sample.title)] {
                try model.plans.save(item, replacing: nil)
            }
            let unchanged = model.plans.reviewRevisionCheck()
            let page = try await input.load()
            #expect(page.items == [selected])
            let saved = try await page.adopt(selected, model: model, checkGrant: {}, verify: {})
            #expect(saved.task == .local(id: selected.id) && saved.reviewIdentity == selected.reviewIdentity)
            #expect(saved.state == .bound && saved.key == input.entry.id)
            #expect(try MeetingActionLedger(home: input.book.home).rows == [saved])
            #expect(TaskLinkStore(home: input.book.home).items.isEmpty)
            try unchanged()
        }
    }

    enum Conflict: CaseIterable, Sendable { case customer, workScope, pendingLink, reservedAction }

    @Test(arguments: Conflict.allCases)
    func unavailableChoicesCannotBeSubmittedDirectly(_ conflict: Conflict) async throws {
        try await isolated { input in
            let model = input.model, home = input.book.home
            let target = try input.item(Sample.target)
            switch conflict {
            case .customer: break
            case .workScope:
                var preferences = model.plans.preferences
                preferences.workScope = .init(excludedProjects: [Sample.project])
                try model.plans.configure(preferences)
            case .pendingLink:
                try model.taskLinks.reserve(id: UUID(), key: input.entry.id, anchor: nil, title: Sample.title)
            case .reservedAction:
                let rows = try MeetingActionLocator.parse(input.entry.doc.body)
                let anchor = try #require(rows.first?.anchor)
                let reservation = MeetingActionBinding(occurrence: input.meeting.id, key: input.entry.id,
                    anchor: anchor, task: .remote(linkID: UUID(), remoteID: nil))
                _ = try MeetingActionLedger(home: home).insert(reservation)
            }
            let linksUnchanged = model.taskLinks.reviewRevisionCheck()
            let baseline = try MeetingActionLedger(home: home)
            await #expect(throws: Problem.self) {
                let page = try await input.load(customer: conflict == .customer ? Sample.outside : nil)
                _ = try await page.adopt(target, model: model, checkGrant: {}, verify: {})
            }
            try linksUnchanged()
            try baseline.check()
        }
    }

    enum Edition: CaseIterable, Sendable { case renamed, oldDuplicate, newDuplicate }

    @Test(arguments: Edition.allCases)
    func unresolvedOldAnchorCannotBeClaimedAgain(_ edition: Edition) async throws {
        // The picker drops both ambiguous rows. Even a different, uniquely
        // selectable row must not be used to bypass an unresolved old anchor.
        let current = edition == .newDuplicate ? Sample.duplicate + "\n- [ ] " + Sample.other : Sample.body
        try await isolated(body: current) { input in
            if edition == .newDuplicate {
                #expect(input.preview.rows.map(\.title) == [Sample.other])
            }
            let prior: String
            switch edition {
            case .renamed: prior = Sample.body.replacingOccurrences(of: Sample.title, with: Sample.original)
            case .oldDuplicate: prior = Sample.duplicate
            case .newDuplicate: prior = Sample.body
            }
            let rows = try MeetingActionLocator.parse(prior)
            let anchor = try #require(rows.first?.anchor)
            let id = UUID()
            let old = MeetingActionBinding(occurrence: input.meeting.id, key: input.entry.id, anchor: anchor,
                task: .local(id: id), reviewIdentity: id, state: .bound)
            let saved = try MeetingActionLedger(home: input.book.home).insert(old)
            await #expect(throws: Problem.self) { try await input.load() }
            try saved.check()
            #expect(input.model.taskLinks.items.isEmpty)
        }
    }

    enum Change: CaseIterable, Sendable {
        case movedOccurrence, revokedCalendar, editedNote, changedBook, removedMount, restoredExtension
        case newerPlan, advancedSeries, otherLink, otherBinding
    }

    private func change(_ change: Change, _ input: Context) throws {
        let model = input.model, home = input.book.home
        switch change {
        case .movedOccurrence, .revokedCalendar: break
        case .editedNote:
            var note = input.entry.doc
            note.body += MeetingNotePolicy.paragraph + Sample.other
            _ = try LibraryStore.save(note, in: input.entry.library)
        case .changedBook:
            let other = try MeetingFixture.row(MeetingFixture.start.addingTimeInterval(Sample.shift))
            _ = try input.book.publish(MeetingNote(other, library: input.entry.library, folder: nil))
        case .removedMount:
            var settings = try LocalState.read(from: model.files.settings)
            try #require(settings.mounts.contains { $0.id == input.entry.id.library })
            settings.mounts.removeAll()
            settings.baselines = nil
            try settings.save(to: model.files.settings)
        case .restoredExtension:
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
        case .newerPlan:
            try PlanStore(home: home).save(PlanItem(title: Sample.other), replacing: nil)
        case .advancedSeries:
            let previous = try input.item(Sample.target)
            try model.plans.mergeSnapshot(Sample.snapshot(history: true), links: [])
            let current = try input.item(Sample.target)
            try #require(current.id == previous.id && current.reviewIdentity != previous.reviewIdentity)
        case .otherLink:
            try TaskLinkStore(home: home).reserve(id: UUID(), key: input.other.id, anchor: nil, title: Sample.other)
        case .otherBinding:
            let rows = try MeetingActionLocator.parse(input.entry.doc.body)
            let anchor = try #require(rows.last?.anchor)
            let unrelated = MeetingActionBinding(occurrence: input.meeting.id, key: input.entry.id,
                anchor: anchor, task: .local(id: UUID()))
            _ = try MeetingActionLedger(home: home).insert(unrelated)
        }
    }

    @Test(arguments: Change.allCases)
    func staleConfirmationPreservesBothIndexes(_ event: Change) async throws {
        try await isolated { input in
            let model = input.model, home = input.book.home
            let page = try await input.load()
            let chosen = try #require(page.items.first { $0.remoteID == Sample.target })
            try change(event, input)
            let meeting = input.meeting
            let live = try MeetingFixture.row(MeetingFixture.start, change: event == .movedOccurrence ? Sample.shift : .zero)
            let baseline = try MeetingActionLedger(home: home)
            let disk = PlanStore(home: home)
            let linksUnchanged = disk.taskLinks.reviewRevisionCheck(), planUnchanged = disk.reviewRevisionCheck()
            await #expect(throws: Problem.self) {
                try await page.adopt(chosen, model: model, checkGrant: {
                    if event == .revokedCalendar { throw MeetingPolicy.unavailable }
                }, verify: {
                    guard live == meeting else { throw MeetingActionPolicy.changed }
                })
            }
            try baseline.check()
            try linksUnchanged()
            try planUnchanged()
        }
    }

    @Test func interruptionBetweenWritesLeavesOneReceiptForExplicitRetry() async throws {
        try await isolated { input in
            let model = input.model, home = input.book.home
            let page = try await input.load()
            let chosen = try #require(page.items.first { $0.remoteID == Sample.target })
            do {
                _ = try await page.adopt(chosen, model: model, checkGrant: {
                    if !model.taskLinks.items.isEmpty { throw MeetingPolicy.unavailable }
                }, verify: {})
                Issue.record("关联写入后撤权，行动项仍被认领")
            } catch let problem as Problem {
                #expect(problem.message == MeetingAdoption.partial.message)
            }
            let reopened = PlanStore(home: home)
            let link = try #require(reopened.taskLinks.items.first)
            #expect(reopened.taskLinks.items == [link] && link.remoteID == Sample.target)
            #expect(link.key == input.entry.id && link.snapshotAt == reopened.lastSync)
            #expect(try MeetingActionLedger(home: home).rows.isEmpty)
            let unchanged = reopened.taskLinks.reviewRevisionCheck()
            let retry = try await input.load()
            let linked = try #require(retry.items.first { $0.id == chosen.id })
            let saved = try await retry.adopt(linked, model: model, checkGrant: {}, verify: {})
            #expect(saved.task == .remote(linkID: link.id, remoteID: Sample.target))
            #expect(try MeetingActionLedger(home: home).rows == [saved])
            try unchanged()
        }
    }
}

extension MeetingAdoptionTests {
    @Test("认领远程任务须同时核实跨进程锁及未决标记", arguments: [false, true])
    func adoptionHonorsPeerCheckpoint(_ alreadyLinked: Bool) async throws {
        try await isolated { input in
            let model = input.model, home = input.book.home
            if alreadyLinked {
                _ = try model.attachExistingTask(input.item(Sample.peer), to: input.entry, version: model.plans.generation)
            }
            let page = try await input.load()
            let item = try #require(page.items.first { $0.remoteID == Sample.peer })
            let checkLinks = model.taskLinks.reviewRevisionCheck()
            let checkpoint = OmniWriteCheckpoint(home: home)
            let token: Data
            do {
                let peer = try checkpoint.acquire()
                defer { withExtendedLifetime(peer) {} }
                await #expect(throws: Problem.self) {
                    try await page.adopt(item, model: model, checkGrant: {}, verify: {})
                }
                try checkLinks()
                #expect(try MeetingActionLedger(home: home).rows.isEmpty)
                token = try peer.reserve()
            }
            await #expect(throws: Problem.self) {
                try await page.adopt(item, model: model, checkGrant: {}, verify: {})
            }
            try checkLinks()
            #expect(try MeetingActionLedger(home: home).rows.isEmpty)
            try checkpoint.acquire().clear(token)
            let saved = try await page.adopt(item, model: model, checkGrant: {}, verify: {})
            #expect(try MeetingActionLedger(home: home).rows == [saved])
            #expect(model.taskLinks.items.map(\.remoteID) == [Sample.peer])
            #expect(try checkpoint.acquire().pending() == nil)
        }
    }
}
