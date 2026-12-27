import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("移除文档链接时保留纪要行动项的回执")
struct MeetingDocumentLinkTests {
    private enum Sample {
        static let title = "核对样稿", renamed = "确认样稿", other = "补充说明"
        static let body = MeetingNotePolicy.actions + "\n- [ ] " + title
        static let remote = "sample-task"
        static let project = PlanFacet(id: "sample-project", path: ["样稿项目"])
        static let damaged = Data("{}".utf8)

        static var snapshot: OmniSnapshot {
            var target = OmniCatalog.Project(id: project.id, name: project.name, folderID: nil, status: .active)
            target.repeating = false
            let record = OmniPlanRecord(id: remote, title: renamed, project: project, tags: [],
                                        planned: nil, due: nil, completed: nil, status: .open)
            let state = OmniCatalog.CompletionState(repeating: false, past: false, modified: nil)
            return OmniSnapshot(items: [record], catalog: .init(folders: [], projects: [target],
                taskIDs: [remote], parents: [:], tags: [], plannedDates: [:], displayOnly: [],
                completionStates: [remote: state], taskMeta: [remote: .init()]))
        }
    }

    private func isolated(_ run: (PlanStore, MeetingActionBinding) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let plans = PlanStore(home: home)
        let key = EntryKey(library: UUID(), document: UUID()), linkID = UUID()
        let source = try #require(try MeetingActionLocator.parse(Sample.body).first)
        let row = try MeetingActionBinding(occurrence: MeetingFixture.row().id, key: key, anchor: source.anchor,
            task: .remote(linkID: linkID, remoteID: nil), projectID: Sample.project.id, folderPath: [])
        try plans.taskLinks.reserve(id: linkID, key: key, anchor: nil, title: Sample.title)
        try run(plans, row)
    }

    @Test(arguments: [false, true], [false, true])
    func receiptRequiresUnlinkFirst(fromEditor: Bool, interrupted: Bool) throws {
        try isolated { plans, reservation in
            let home = plans.reportHome, key = reservation.key
            let link = try #require(plans.taskLinks.items.first)
            try plans.taskLinks.bind(id: link.id, remoteID: Sample.remote)
            try plans.mergeSnapshot(Sample.snapshot, links: plans.taskLinks.items)
            let item = try #require(plans.items.first)
            let visible = try #require(plans.displayTaskLinks(for: key).first)
            try #require(visible.title == Sample.renamed)
            let version = plans.generation
            @MainActor func remove() throws {
                if fromEditor { _ = try plans.detachDocument(item, version: version) }
                else { try plans.removeDocumentLink(visible) }
            }
            // Another window can publish an action after the user opened the dialog.
            var binding = reservation
            if !interrupted {
                binding.state = .bound
                binding.task = .remote(linkID: link.id, remoteID: Sample.remote)
                binding.reviewIdentity = item.reviewIdentity
            }
            let ledger = try MeetingActionLedger(home: home).insert(binding)
            let unchanged = plans.taskLinks.reviewRevisionCheck()
            let planUnchanged = plans.reviewRevisionCheck()
            do {
                try remove()
                Issue.record("移除了行动项仍需使用的回执")
            } catch let problem as Problem {
                #expect(problem.message == TaskLinkArchivePolicy.meetingAction.message)
            }
            #expect(plans.generation == version && plans.items == [item])
            try unchanged()
            try planUnchanged()
            try ledger.check()

            let catalog = try #require(plans.catalog)
            let synced = try #require(plans.lastSync)
            @MainActor func review(_ current: MeetingActionLedger) throws -> MeetingReconciliation.Index {
                try MeetingReconciliation.Index(ledger: current, key: key, occurrence: binding.occurrence,
                    body: Sample.body, items: plans.items, links: plans.taskLinks.items,
                    catalog: catalog, lastSync: synced)
            }
            let claimed = interrupted ? try review(ledger).apply(.claim(binding.id)) : ledger
            let unlinked = try review(claimed).apply(.unlink(binding.id))
            try unchanged()
            try remove()
            try planUnchanged()
            try unlinked.check()
            let reopened = PlanStore(home: home)
            #expect(reopened.taskLinks.items.isEmpty && reopened.items.first?.key == nil)
            #expect(reopened.items.first?.reviewIdentity == item.reviewIdentity)
            let closeout = try CloseoutCompletionMeetings(project: Sample.project.id, items: reopened.items,
                links: reopened.taskLinks.items, work: reopened.preferences.workScope, catalog: catalog, lastSync: synced)
            try closeout.verify(home: home)
        }
    }

    @Test func pendingRemovalWaitsForDispatchAndKeepsTheReservation() throws {
        try isolated { plans, reservation in
            let home = plans.reportHome
            let ledger = try MeetingActionLedger(home: home).insert(reservation)
            let link = try #require(plans.displayTaskLinks(for: reservation.key).first)
            let unchanged = plans.taskLinks.reviewRevisionCheck()
            let checkpoint = OmniWriteCheckpoint(home: home)
            let token = try withExtendedLifetime(checkpoint.acquire()) { lease in
                #expect(throws: Problem.self) { try plans.removeDocumentLink(link) }
                return try lease.reserve()
            }
            #expect(throws: Problem.self) { try plans.removeDocumentLink(link) }
            try unchanged()
            try ledger.check()
            try checkpoint.acquire().clear(token)
            try plans.removeDocumentLink(link)
            try ledger.check()
            #expect(TaskLinkStore(home: home).items.isEmpty)
            #expect(try MeetingActionLedger(home: home).rows == [reservation])
        }
    }

    @Test func unrelatedLegacyLinksRemainRemovableAndUnreadableLedgerStopsRemoval() throws {
        try isolated { plans, reservation in
            let home = plans.reportHome
            let ledger = try MeetingActionLedger(home: home).insert(reservation)
            let other = UUID()
            try plans.taskLinks.reserve(id: other, key: reservation.key, anchor: nil, title: Sample.other)
            try plans.taskLinks.bind(id: other, remoteID: Sample.remote)
            let link = try #require(plans.taskLinks.items.first { $0.id == other })
            try plans.removeDocumentLink(link)
            try ledger.check()
            let remaining = try #require(plans.taskLinks.items.first)
            let unchanged = plans.taskLinks.reviewRevisionCheck()
            let file = home.appending(path: MeetingActionLedgerPolicy.file)
            try Sample.damaged.write(to: file)
            #expect(throws: Problem.self) { try plans.removeDocumentLink(remaining) }
            try unchanged()
            #expect(try Data(contentsOf: file) == Sample.damaged)
        }
    }
}
