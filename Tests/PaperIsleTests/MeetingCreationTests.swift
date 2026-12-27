import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("会议行动项创建占位与回执")
struct MeetingCreationTests {
    private typealias Ledger = MeetingActionLedger
    private enum Sample {
        static let title = "复核合成样稿 Alpha", other = "整理合成附件"
        static let pending = "\n- [ ] ", checked = "\n- [x] "
        static let body = MeetingNotePolicy.actions + pending + title
        static let pair = body + pending + other
        static let renamed = MeetingNotePolicy.actions + pending + other
        static let receipt = "sample-receipt", known = "sample-existing"
        static let historical = receipt + ".1", malformed = "invalid/receipt"
        static let root = "sample-root", child = "sample-child", project = "sample-project"
        static let outside = "sample-outside", otherRoot = "sample-sibling", name = "同名示例"
    }

    @MainActor private struct Fixture {
        let home: URL
        let meeting: Meeting
        let key = EntryKey(library: UUID(), document: UUID())
        let store: PlanStore
        let action: MeetingActions.Action

        init(home: URL) throws {
            self.home = home
            meeting = try MeetingFixture.row(MeetingFixture.start)
            store = PlanStore(home: home)
            action = try #require(MeetingActions.parse(Sample.body).first)
        }

        func reserve(_ task: MeetingActionTask, body: String = Sample.body,
                     selection: MeetingActions.Action? = nil, projectID: String? = nil,
                     customerID: String? = nil) throws -> MeetingCreation {
            try MeetingCreation.reserve(meeting: meeting, key: key, body: body, action: selection ?? action,
                                        task: task, projectID: projectID, customerID: customerID, store: store, home: home)
        }

        func onlyRow() throws -> MeetingActionBinding {
            let rows = try Ledger(home: home).rows
            let row = try #require(rows.first)
            try #require(rows == [row])
            return row
        }
    }

    private func isolated(_ test: (Fixture) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try test(Fixture(home: home))
    }

    @Test func localCommitRequiresSavedItemAndKeepsExactSource() throws {
        try isolated { f in
            let item = PlanItem(title: f.action.title, key: f.key)
            let task = MeetingActionTask.local(id: item.id)
            let request = try f.reserve(task)
            let row = try f.onlyRow()
            #expect(row.key == f.key && row.occurrence == f.meeting.id)
            let anchor = try #require(MeetingActionLocator.parse(Sample.body).first?.anchor)
            #expect(row.anchor == anchor)
            #expect(row.task == task && row.state == .reserved && row.reviewIdentity == nil)
            #expect(row.projectID == nil && row.folderPath == nil)
            #expect(throws: Problem.self) { try request.commit(store: f.store) }
            #expect(try f.onlyRow() == row)
            try f.store.save(item, replacing: nil, verifyBeforeCommit: request.check)
            request.cancelIfUnsent(store: f.store)
            #expect(try f.onlyRow() == row)
            try request.commit(store: f.store)
            var expected = row
            expected.state = .bound
            expected.reviewIdentity = item.reviewIdentity
            request.cancelIfUnsent(store: f.store)
            #expect(try f.onlyRow() == expected)
            #expect(PlanStore(home: f.home).items == [item])
        }
    }

    @Test func remoteCommitWaitsForMatchingReceiptAndDefersReviewIdentity() throws {
        try isolated { f in
            let id = UUID()
            let request = try f.reserve(.remote(linkID: id, remoteID: nil))
            let row = try f.onlyRow()
            try f.store.taskLinks.reserve(id: id, key: f.key, anchor: nil, title: f.action.title)
            try request.check()
            #expect(throws: Problem.self) { try request.commit(store: f.store) }
            request.cancelIfUnsent(store: f.store)
            #expect(try f.onlyRow() == row)
            try f.store.taskLinks.bind(id: id, remoteID: Sample.receipt)
            try request.commit(store: f.store)
            var expected = row
            expected.state = .bound
            expected.task = .remote(linkID: id, remoteID: Sample.receipt)
            #expect(try f.onlyRow() == expected)
            #expect(expected.reviewIdentity == nil)
            #expect(TaskLinkStore(home: f.home).items == f.store.taskLinks.items)
        }
    }

    @Test func receiptMustBeNewAcrossDocumentsAndIdentifyALiveTask() throws {
        try isolated { f in
            let other = EntryKey(library: f.key.library, document: UUID())
            let existing = UUID(), id = UUID()
            try f.store.taskLinks.reserve(id: existing, key: other, anchor: nil, title: Sample.other)
            try f.store.taskLinks.bind(id: existing, remoteID: Sample.known)
            let request = try f.reserve(.remote(linkID: id, remoteID: nil))
            try f.store.taskLinks.reserve(id: id, key: f.key, anchor: nil, title: f.action.title)
            let links = f.store.taskLinks.items
            for receipt in [Sample.known, Sample.malformed, Sample.historical] {
                #expect(throws: Problem.self) { try request.checkReceipt(receipt) }
            }
            try request.checkReceipt(Sample.receipt)
            #expect(TaskLinkStore(home: f.home).items == links)
            #expect(try f.onlyRow().state == .reserved)
        }
    }

    @Test func unrelatedPlanChangeRetainsHostReceiptWithoutClaimingAnInstance() throws {
        try isolated { f in
            let id = UUID()
            let request = try f.reserve(.remote(linkID: id, remoteID: nil))
            try f.store.taskLinks.reserve(id: id, key: f.key, anchor: nil, title: f.action.title)
            let other = PlanStore(home: f.home)
            try other.save(PlanItem(title: Sample.other), replacing: nil)
            try request.checkReceipt(Sample.receipt)
            try f.store.taskLinks.bind(id: id, remoteID: Sample.receipt)
            #expect(throws: Problem.self) { try request.commit(store: f.store) }
            let restarted = PlanStore(home: f.home)
            #expect(restarted.taskLinks.items.first?.remoteID == Sample.receipt)
            #expect(restarted.items.count == 1)
            let pending = try f.onlyRow()
            #expect(pending.state == .reserved && pending.reviewIdentity == nil)
        }
    }

    @Test func wrongDocumentCannotClaimLocalTaskOrRemoteReceipt() throws {
        try isolated { f in
            let other = EntryKey(library: UUID(), document: f.key.document)
            let item = PlanItem(title: f.action.title, key: other)
            let request = try f.reserve(.local(id: item.id))
            let row = try f.onlyRow()
            try f.store.save(item, replacing: nil)
            #expect(throws: Problem.self) { try request.commit(store: f.store) }
            #expect(try f.onlyRow() == row)
        }
        try isolated { f in
            let other = EntryKey(library: UUID(), document: f.key.document)
            let id = UUID()
            let request = try f.reserve(.remote(linkID: id, remoteID: nil))
            let row = try f.onlyRow()
            try f.store.taskLinks.reserve(id: id, key: other, anchor: nil, title: f.action.title)
            try f.store.taskLinks.bind(id: id, remoteID: Sample.receipt)
            #expect(throws: Problem.self) { try request.commit(store: f.store) }
            #expect(try f.onlyRow() == row)
        }
    }

    @Test func invalidSelectionsNeverReserveOrWriteTasks() throws {
        try isolated { f in
            let task = MeetingActionTask.local(id: UUID())
            let invalid = [MeetingNotePolicy.actions, Sample.renamed, "\n" + Sample.body,
                           MeetingNotePolicy.actions + Sample.checked + Sample.title,
                           Sample.body + Sample.pending + Sample.title,
                           Sample.body + Sample.checked + Sample.title.uppercased()]
            for body in invalid {
                #expect(throws: Problem.self) { try f.reserve(task, body: body) }
            }
            #expect(throws: Problem.self) { try f.reserve(.remote(linkID: UUID(), remoteID: Sample.receipt)) }
            let ledger = try Ledger(home: f.home)
            #expect(ledger.rows.isEmpty)
            #expect(f.store.items.isEmpty && f.store.taskLinks.items.isEmpty)
        }
    }

    @Test func pendingAndEditedRowsCannotBeRecreatedAcrossDestinations() throws {
        try isolated { f in
            let remote = MeetingActionTask.remote(linkID: UUID(), remoteID: nil)
            let request = try f.reserve(remote)
            let row = try f.onlyRow()
            let local = MeetingActionTask.local(id: UUID())
            for body in [Sample.body, "\n" + Sample.body, Sample.renamed, "\n" + Sample.renamed] {
                let selection = try #require(MeetingActions.parse(body).first)
                #expect(throws: Problem.self) { try f.reserve(local, body: body, selection: selection) }
            }
            try request.check()
            #expect(try f.onlyRow() == row)
            request.cancelIfUnsent(store: f.store)
            #expect(try Ledger(home: f.home).rows.isEmpty)
            let retry = try f.reserve(local)
            retry.cancelIfUnsent(store: f.store)
            #expect(try Ledger(home: f.home).rows.isEmpty)
        }
    }

    @Test func unrelatedActionInSameEditionCanBeReservedAndCancelledIndependently() throws {
        try isolated { f in
            let item = PlanItem(title: f.action.title, key: f.key)
            let request = try f.reserve(.local(id: item.id), body: Sample.pair)
            try f.store.save(item, replacing: nil)
            try request.commit(store: f.store)
            let original = try f.onlyRow()
            let second = try #require(MeetingActions.parse(Sample.pair).last)
            let next = try f.reserve(.remote(linkID: UUID(), remoteID: nil), body: Sample.pair, selection: second)
            try next.check()
            next.cancelIfUnsent(store: f.store)
            #expect(try f.onlyRow() == original)
        }
    }

    @Test func workScopeFreezesProjectAndImmediateParentFirstPath() throws {
        try isolated { f in
            var project = OmniCatalog.Project(id: Sample.project, name: Sample.name,
                                              folderID: Sample.child, status: .active)
            project.revisionDate = MeetingFixture.start
            var outside = OmniCatalog.Project(id: Sample.outside, name: Sample.name,
                                              folderID: Sample.otherRoot, status: .active)
            outside.revisionDate = project.revisionDate
            let catalog = OmniCatalog(folders: [.init(id: Sample.root, name: Sample.name, parentID: nil),
                                                .init(id: Sample.otherRoot, name: Sample.name, parentID: nil),
                                                .init(id: Sample.child, name: Sample.name, parentID: Sample.root)],
                                      projects: [project, outside], taskIDs: [], parents: [:])
            try f.store.mergeSnapshot(.init(items: [], catalog: catalog), links: [])
            let local = MeetingActionTask.local(id: UUID())
            #expect(throws: Problem.self) { try f.reserve(local, projectID: Sample.project, customerID: Sample.otherRoot) }
            var preferences = f.store.preferences
            preferences.workScope = .init(includedFolders: [Sample.root])
            try f.store.configure(preferences)
            #expect(throws: Problem.self) { try f.reserve(local) }
            #expect(throws: Problem.self) { try f.reserve(local, projectID: Sample.outside) }
            _ = try f.reserve(local, projectID: Sample.project, customerID: Sample.root)
            let row = try f.onlyRow()
            #expect(row.projectID == Sample.project && row.customerID == Sample.root)
            #expect(row.folderPath == [Sample.child, Sample.root])
        }
    }

    @Test func stalePlanOrLinkFilesBlockReservationAndPreserveExistingEvidence() throws {
        try isolated { f in
            let item = PlanItem(title: f.action.title, key: f.key)
            let request = try f.reserve(.local(id: item.id))
            let row = try f.onlyRow()
            try PlanStore(home: f.home).save(item, replacing: nil)
            request.cancelIfUnsent(store: f.store)
            #expect(try f.onlyRow() == row)
        }
        try isolated { f in
            let peer = PlanStore(home: f.home)
            let local = MeetingActionTask.local(id: UUID())
            try peer.save(PlanItem(title: Sample.other), replacing: nil)
            #expect(throws: Problem.self) { try f.reserve(local) }
            f.store.reload()
            try peer.taskLinks.reserve(id: UUID(), key: f.key, anchor: nil, title: Sample.other)
            #expect(throws: Problem.self) { try f.reserve(local) }
            #expect(try Ledger(home: f.home).rows.isEmpty)
            f.store.reload()
            let request = try f.reserve(local)
            let row = try f.onlyRow()
            try peer.taskLinks.reserve(id: UUID(), key: f.key, anchor: nil, title: Sample.title)
            request.cancelIfUnsent(store: f.store)
            #expect(try f.onlyRow() == row)
        }
    }

    @Test func replacingLedgerWithIdenticalReservationInvalidatesQueuedWork() throws {
        try isolated { f in
            let item = PlanItem(title: f.action.title, key: f.key)
            let request = try f.reserve(.local(id: item.id))
            let row = try f.onlyRow()
            let replaced = try Ledger(home: f.home).unlink(row).insert(row)
            #expect(throws: Problem.self) { try request.check() }
            #expect(throws: Problem.self) {
                try f.store.save(item, replacing: nil, verifyBeforeCommit: request.check)
            }
            request.cancelIfUnsent(store: f.store)
            try replaced.check()
            #expect(PlanStore(home: f.home).items.isEmpty)
            #expect(try f.onlyRow() == row)
        }
    }
}
