import Foundation
import IsleCore
import IsleStorage
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("会议行动项出队复核", .serialized)
struct MeetingDispatchTests {
    enum Change: CaseIterable, Sendable {
        case appearance, movedOccurrence, editedNote, unstagedEdit, changedBook, changedLedger
        case revokedExtension, restoredExtension, removedMount, changedPlan, boundReservation, replacedReservation
        case replacedLease
    }

    private enum Sample {
        static let timeout = DispatchTimeInterval.seconds(10)
        static let offset: TimeInterval = 60
        static let selected = "核对材料", other = "整理清单"
        static let body = [MeetingNotePolicy.actions, "- [ ] " + selected, "- [ ] " + other].joined(separator: "\n")
        static let edited = body.replacingOccurrences(of: selected, with: "重新核对材料")
        static let receipt = "meeting-inbox", recovered = "recovered-task"
        static let reply = Data(#"{"id":"\#(receipt)"}"#.utf8)
        static let remaining = 1

        static func inbox(_ ids: [String]) -> OmniSnapshot {
            let tasks = ids.map {
                OmniPlanRecord(id: $0, title: other, project: nil, tags: [], planned: nil,
                               due: nil, completed: nil, status: .open)
            }
            return OmniSnapshot(items: tasks, catalog: .init(folders: [], projects: [], taskIDs: ids, parents: [:]))
        }
    }

    private struct Request: Decodable {
        let title: String, note: String
        let project: String?
    }

    private func prepare(_ model: Workspace, library: UUID, row: Meeting) async throws
        -> (MeetingBook, Entry, MeetingSubmission) {
        let book = try await MeetingBook(home: model.files.home).save(row, library: library,
            folder: nil, model: model, verify: {})
        let key = try #require(book[row]?.key)
        let initial = try #require(model.materialEntry(key))
        var note = initial.doc
        note.body = Sample.body
        _ = try LibraryStore.save(note, in: initial.library)
        model.refresh()
        try await PDFPanelFixture.settle(PDFOriginalSession(), model)
        try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
        let entry = try #require(model.materialEntry(key))
        let preview = try await MeetingActions.load(key, book: book, meeting: row, model: model, verify: {})
        let action = try #require(preview.rows.first)
        let submission = MeetingSubmission(preview: preview, action: action, destination: .omniFocus,
                                           version: model.plans.generation)
        return (book, entry, submission)
    }

    private func change(_ input: Change, model: Workspace, book: MeetingBook, entry: Entry,
                        event: OSAllocatedUnfairLock<Meeting>, pending: TaskLink) throws {
        switch input {
        case .appearance, .revokedExtension, .removedMount:
            var settings = try LocalState.read(from: model.files.settings)
            if input == .appearance { settings.serif.toggle() }
            if input == .revokedExtension { settings.extensions = nil }
            if input == .removedMount {
                try #require(settings.mounts.contains { $0.id == entry.id.library })
                settings.mounts.removeAll()
                settings.baselines = nil
            }
            try settings.save(to: model.files.settings)
        case .restoredExtension:
            let original = model.omniRefresh.permit
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            try #require(!original.current && model.companionEnabled && model.omniRefresh.permit.current)
        case .movedOccurrence:
            let moved = try MeetingFixture.row(MeetingFixture.start, change: Sample.offset)
            try #require(event.withLock { $0.id } == moved.id)
            event.withLock { $0 = moved }
        case .editedNote:
            var note = entry.doc
            note.body = Sample.edited
            _ = try LibraryStore.save(note, in: entry.library)
        case .unstagedEdit:
            let tab = try #require(model.editor(for: entry.id))
            tab.input.body = Sample.edited
            try #require(tab.hasEdits && tab.needsDecision)
        case .changedBook:
            let other = try MeetingFixture.row(MeetingFixture.start.addingTimeInterval(Sample.offset))
            _ = try book.publish(MeetingNote(other, library: entry.library, folder: nil))
        case .changedLedger:
            let ledger = try MeetingActionLedger(home: book.home)
            let row = try #require(ledger.rows.first { $0.key == pending.key })
            _ = try ledger.unlink(row).insert(row)
        case .changedPlan:
            try PlanStore(home: book.home).save(PlanItem(title: Sample.other), replacing: nil)
        case .replacedLease:
            // A replacement can have an empty checkpoint just like the original.
            let path = book.home.appending(path: OmniWriteCheckpoint.Policy.lockName)
            try FileManager.default.moveItem(at: path, to: book.home.appending(path: UUID().uuidString))
            let replacement = try OmniWriteCheckpoint(home: book.home).acquire()
            #expect(try replacement.pending() == nil)
        case .boundReservation:
            try model.taskLinks.bind(id: pending.id, remoteID: Sample.recovered)
        case .replacedReservation:
            let external = TaskLinkStore(home: book.home)
            try external.remove(id: pending.id)
            try external.reserve(id: pending.id, key: pending.key, anchor: nil, title: Sample.other)
        }
    }

    @Test(arguments: Change.allCases)
    func recheckAfterReservationBeforeTransport(_ input: Change) async throws {
        try await CitationFixture.run(mounted: true) { model, _, source in
            let row = try MeetingFixture.row(MeetingFixture.start)
            let (book, entry, submission) = try await prepare(model, library: source.id.library, row: row)
            if input == .unstagedEdit {
                // Keep the saved file and draft archive unchanged even on a slow runner.
                model.edit(entry, opening: .background)
                let tab = try #require(model.editor(for: entry.id))
                await tab.pauseOrganization()
                try #require(!tab.needsDecision)
            }
            defer { if let tab = model.editor(for: entry.id) { model.releaseEditor(tab) } }
            let event = OSAllocatedUnfairLock(initialState: row)
            let calls = OSAllocatedUnfairLock(initialState: [Data]())
            let host = OmniFocusBridge { data in
                calls.withLock { $0.append(data) }
                return Sample.reply
            }
            let transfer = TaskTransfer(store: model.taskLinks, destination: host,
                                        authorization: { model.omniRefresh.permit }, canAccess: { model.companionEnabled })
            try model.taskLinks.reserve(id: UUID(), key: source.id, anchor: nil, title: Sample.other)
            let previous = model.taskLinks.items
            // The outer check blocks only the serial lane. The main actor can change a
            // real reservation after it reaches disk, before the meeting check runs.
            let ready = AsyncStream<Void>.makeStream()
            let gate = DispatchSemaphore(value: .zero)
            let job = Task { @MainActor in
                defer { ready.continuation.finish() }
                try await OmniAutomation.checkingBeforeDispatch({
                    ready.continuation.yield()
                    guard gate.wait(timeout: .now() + Sample.timeout) == .success else {
                        Issue.record("等待会议出队复核超时")
                        throw MeetingActionPolicy.changed
                    }
                }) {
                    try await submission.submit(meeting: row, book: book, model: model,
                                                transfer: transfer, checkGrant: {}) {
                        guard event.withLock({ $0 }) == row else { throw MeetingPolicy.unavailable }
                    }
                }
            }
            defer { job.cancel(); gate.signal() }
            var events = ready.stream.makeAsyncIterator()
            let entered: Void? = await events.next()
            guard entered != nil else {
                try await job.value
                Issue.record("会议提交未经过自动化队列")
                return
            }
            let pending = try #require(TaskLinkStore(home: book.home).items.first { $0.key == entry.id })
            try #require(pending.remoteID == nil && pending.title == Sample.selected && transfer.busy)
            try change(input, model: model, book: book, entry: entry, event: event, pending: pending)
            gate.signal()
            switch input {
            case .appearance:
                try await job.value
            case .boundReservation, .replacedReservation:
                await #expect(throws: Problem.self) { try await job.value }
            default:
                await #expect(throws: TaskNotCreated.self) { try await job.value }
            }
            let reopened = TaskLinkStore(home: book.home)
            let saved = reopened.items.first { $0.id == pending.id }
            #expect(reopened.issue == nil && !transfer.busy)
            #expect(reopened.items.filter { $0.id != pending.id } == previous)
            if input == .unstagedEdit {
                #expect(try DraftStore.load(home: book.home).items.isEmpty)
                try MeetingBook.verify(entry)
                #expect(model.editor(for: entry.id)?.input.body == Sample.edited)
            }
            let sent = calls.withLock { $0 }
            if input == .appearance {
                try #require(sent.count == 1)
                let request = try JSONDecoder().decode(Request.self, from: sent[0])
                let route = TaskBacklink(key: entry.id, id: pending.id)
                #expect(request.title == Sample.selected && request.project == nil)
                #expect(request.note.contains(route.address) && !request.note.contains(Sample.other))
                #expect(saved?.remoteID == Sample.receipt)
                let binding = try #require(MeetingActionLedger(home: book.home).rows.first)
                #expect(binding.key == entry.id && binding.occurrence == row.id && binding.state == .bound)
                #expect(binding.task == .remote(linkID: pending.id, remoteID: Sample.receipt))
            } else {
                #expect(sent.isEmpty)
                switch input {
                case .boundReservation: #expect(saved?.remoteID == Sample.recovered)
                case .replacedReservation: #expect(saved?.title == Sample.other && saved?.remoteID == nil)
                default: #expect(saved == nil)
                }
            }
        }
    }

    @Test func fullDocumentBlocksOnlyInboxAndUnknownCatalogStillAllowsIt() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let plans = PlanStore(home: home)
        let key = EntryKey(library: UUID(), document: UUID())
        let initial = MeetingCapacity(plans: plans, key: key)
        #expect(initial.remote == nil && initial.document == TaskLinkPolicy.maxPerDocument)
        try initial.check(.omniFocus)
        for index in 0..<TaskLinkPolicy.maxPerDocument {
            try plans.taskLinks.reserve(id: UUID(), key: key, anchor: nil, title: Sample.selected + String(index))
        }
        let full = MeetingCapacity(plans: plans, key: key)
        #expect(full.document == .zero && full.local == initial.local - TaskLinkPolicy.maxPerDocument)
        #expect(full.reserved == TaskLinkPolicy.maxPerDocument)
        #expect(full.links == initial.links - TaskLinkPolicy.maxPerDocument)
        #expect(throws: Problem.self) { try full.check(.omniFocus) }
        try full.check(.local)
        let other = EntryKey(library: key.library, document: UUID())
        try MeetingCapacity(plans: plans, key: other).check(.omniFocus)
    }
}

extension MeetingDispatchTests {
    @Test(arguments: [Change.editedNote, .changedBook, .changedPlan, .changedLedger])
    func changesWhileWaitingForMainActorStopTransport(_ input: Change) async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row()
            let (book, entry, proposal) = try await prepare(model, library: source.id.library, row: meeting)
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let injected = OSAllocatedUnfairLock(initialState: false)
            let transfer = TaskTransfer(store: model.taskLinks, destination: OmniFocusBridge { _ in
                calls.withLock { $0 += 1 }
                return Sample.reply
            }, authorization: { model.omniRefresh.permit }, canAccess: { true })
            await #expect(throws: TaskNotCreated.self) {
                try await proposal.submit(meeting: meeting, book: book, model: model, transfer: transfer,
                    checkGrant: {
                        // The final live editor check is the first one after the
                        // durable outbox row has been published and unlocked.
                        guard let pending = model.taskLinks.items.first(where: { $0.key == entry.id }) else { return }
                        try self.change(input, model: model, book: book, entry: entry,
                                        event: OSAllocatedUnfairLock(initialState: meeting), pending: pending)
                        injected.withLock { $0 = true }
                    }, verify: {})
            }
            #expect(injected.withLock { $0 })
            #expect(calls.withLock { $0 } == .zero)
            #expect(TaskLinkStore(home: book.home).items.isEmpty)
            let remaining = try MeetingActionLedger(home: book.home).rows
            if input == .changedLedger || input == .changedPlan {
                #expect(remaining.count == 1 && remaining.first?.state == .reserved)
            } else { #expect(remaining.isEmpty) }
        }
    }

    @Test(arguments: [false, true])
    func localCommitRejectsLateSourceOrDraft(_ draft: Bool) async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row()
            let (book, entry, remote) = try await prepare(model, library: source.id.library, row: meeting)
            let proposal = MeetingSubmission(preview: remote.preview, action: remote.action,
                                             destination: .local, version: model.plans.generation)
            await #expect(throws: Problem.self) {
                try await proposal.submit(meeting: meeting, book: book, model: model, checkGrant: {
                    let reserved = try MeetingActionLedger(home: book.home).rows.first != nil
                    if draft && !reserved {
                        // Draft writers use the same directory lock. Publish
                        // before reservation, after the initial source read.
                        let record = try DraftRecord(id: UUID(), library: entry.library, original: entry.doc,
                            existing: true, folderID: nil, title: entry.doc.title, body: Sample.edited,
                            tags: String(), attributes: [], fileNames: [], removedNames: [])
                        _ = try DraftStore.load(home: book.home).saving(record)
                    } else if !draft && reserved {
                        var note = entry.doc
                        note.body = Sample.edited
                        _ = try LibraryStore.save(note, in: entry.library)
                    }
                }, verify: {})
            }
            let plans = PlanStore(home: book.home)
            #expect(plans.issue == nil && plans.items.isEmpty)
            #expect(try MeetingActionLedger(home: book.home).rows.isEmpty)
            if draft {
                #expect(try DraftStore.load(home: book.home).items.first?.body == Sample.edited)
            } else {
                let library = try LibraryStore.load(at: entry.library.root)
                #expect(library.documents.first { $0.id == entry.doc.id }?.body == Sample.edited)
            }
        }
    }

    @Test func lastSyncSlotCannotBeSpentTwice() async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row()
            let (book, entry, request) = try await prepare(model, library: source.id.library, row: meeting)
            let plans = model.plans
            let ids = (0..<(PlanPolicy.maxRemote - Sample.remaining)).map { "sample-\($0)" }
            try plans.mergeSnapshot(Sample.inbox(ids), links: [], at: Date().addingTimeInterval(-Sample.offset))
            let initial = MeetingCapacity(plans: plans, key: entry.id)
            try #require(initial.remote == Sample.remaining)
            let pending = UUID()
            try plans.taskLinks.reserve(id: pending, key: source.id, anchor: nil, title: Sample.other)
            let blocked = MeetingCapacity(plans: plans, key: entry.id)
            #expect(blocked.remote == .zero && blocked.local == initial.local - Sample.remaining)
            #expect(throws: Problem.self) { try blocked.check(.omniFocus) }
            try plans.taskLinks.remove(id: pending)

            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let transfer = TaskTransfer(store: plans.taskLinks, destination: OmniFocusBridge { _ in
                calls.withLock { $0 += 1 }
                return Sample.reply
            }, authorization: { model.omniRefresh.permit }, canAccess: { true })
            let first = MeetingSubmission(preview: request.preview, action: request.action,
                                          destination: .omniFocus, version: plans.generation)
            try await first.submit(meeting: meeting, book: book, model: model, transfer: transfer,
                                   checkGrant: {}, verify: {})
            let reopened = PlanStore(home: book.home)
            let after = MeetingCapacity(plans: reopened, key: source.id)
            #expect(after.remote == .zero && after.local == blocked.local)
            #expect(after.problem(for: .omniFocus)?.message == MeetingSubmissionUI.remoteFull.message)
            try after.check(.local)
            let other = try #require(request.preview.rows.first { $0.id != first.action.id })
            let second = MeetingSubmission(preview: request.preview, action: other,
                                           destination: .omniFocus, version: plans.generation)
            await #expect(throws: Problem.self) {
                try await second.submit(meeting: meeting, book: book, model: model, transfer: transfer,
                                        checkGrant: {}, verify: {})
            }
            #expect(calls.withLock { $0 } == Sample.remaining)
            #expect(try MeetingActionLedger(home: book.home).rows.count == Sample.remaining)
            #expect(plans.taskLinks.items == reopened.taskLinks.items)
        }
    }

    @Test func syncedReceiptsOnlyCountOnceAndAbsentTasksReleaseTheirRemoteSlots() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let plans = PlanStore(home: home)
        let key = EntryKey(library: UUID(), document: UUID())
        let id = UUID()
        try plans.mergeSnapshot(Sample.inbox([Sample.receipt]), links: [], at: Date().addingTimeInterval(-Sample.offset))
        let baseline = MeetingCapacity(plans: plans, key: key)
        try plans.taskLinks.reserve(id: id, key: key, anchor: nil, title: Sample.selected)
        try plans.taskLinks.bind(id: id, remoteID: Sample.receipt)
        let known = MeetingCapacity(plans: plans, key: key)
        #expect(known.reserved == .zero && known.local == baseline.local && known.remote == baseline.remote)
        try plans.mergeSnapshot(Sample.inbox([]), links: plans.taskLinks.items,
                                at: Date().addingTimeInterval(Sample.offset))
        let missing = MeetingCapacity(plans: plans, key: key)
        #expect(missing.reserved == .zero && missing.local == baseline.local && missing.remote == PlanPolicy.maxRemote)
    }

    @Test(arguments: [false, true])
    func interruptedOrHistoricalReplyDoesNotReplay(_ historical: Bool) async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row()
            let (book, entry, proposal) = try await prepare(model, library: source.id.library, row: meeting)
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let host = OmniFocusBridge { _ in
                calls.withLock { $0 += 1 }
                if historical { return Data(#"{"id":"old.1"}"#.utf8) }
                throw OmniFocusScript.uncertain
            }
            let transfer = TaskTransfer(store: model.taskLinks, destination: host,
                authorization: { model.omniRefresh.permit }, canAccess: { model.companionEnabled })
            for _ in 0..<2 {
                await #expect(throws: (any Error).self) {
                    try await proposal.submit(meeting: meeting, book: book, model: model, transfer: transfer,
                                              checkGrant: {}, verify: {})
                }
            }
            #expect(calls.withLock { $0 } == 1)
            let slot = try #require(TaskLinkStore(home: book.home).items.first)
            let rows = try MeetingActionLedger(home: book.home).rows
            #expect(slot.key == entry.id && slot.remoteID == nil)
            #expect(rows.count == 1 && rows.first?.state == .reserved)
            #expect(rows.first?.task == .remote(linkID: slot.id, remoteID: nil))
        }
    }

    @Test func confirmedLocalCreatesOneStableBinding() async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row()
            let (book, entry, remote) = try await prepare(model, library: source.id.library, row: meeting)
            let proposal = MeetingSubmission(preview: remote.preview, action: remote.action,
                                             destination: .local, version: model.plans.generation)
            try await proposal.submit(meeting: meeting, book: book, model: model, checkGrant: {}, verify: {})
            let task = try #require(PlanStore(home: book.home).items.first { $0.key == entry.id })
            let record = try #require(MeetingActionLedger(home: book.home).rows.first)
            #expect(record.state == .bound && record.task == .local(id: task.id))
            let located = try MeetingActionLocator.parse(entry.doc.body)
            #expect(record.anchor == located.first?.anchor)
        }
    }
}

extension MeetingDispatchTests {
    @Test func projectFieldsReachOnlyTheSelectedRoute() async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row()
            let (book, _, proposal) = try await prepare(model, library: source.id.library, row: meeting)
            let folder = OmniCatalog.Folder(id: "customer", name: "合成目录", parentID: nil)
            var target = OmniCatalog.Project(id: "target", name: "合成项目", folderID: folder.id, status: .active)
            target.revisionDate = MeetingFixture.start
            target.repeating = false
            let directory = OmniCatalog(folders: [folder], projects: [target], taskIDs: [], parents: [:],
                tags: [], plannedDates: [:], displayOnly: [], completionStates: [:], taskMeta: [:],
                capabilities: .init(planned: true))
            let plans = model.plans
            try plans.mergeSnapshot(.init(items: [], catalog: directory), links: [])
            var settings = plans.preferences
            settings.workScope = .init(includedFolders: [folder.id])
            try plans.configure(settings)
            var options = MeetingProjectOptions()
            options.projectID = target.id
            options.customerID = folder.id
            options.estimatedMinutes = PlanCapacitySettings.defaultBlock
            let task = MeetingSubmission(preview: proposal.preview, action: proposal.action, destination: .omniFocus,
                                          version: plans.generation, projectOptions: options)
            let sent = OSAllocatedUnfairLock(initialState: [Data]())
            let transfer = TaskTransfer(store: plans.taskLinks, destination: OmniFocusBridge { payload in
                sent.withLock { $0.append(payload) }
                return Sample.reply
            }, authorization: { model.omniRefresh.permit }, canAccess: { true })
            try await task.submit(meeting: meeting, book: book, model: model, transfer: transfer,
                                  checkGrant: {}, verify: {})
            let calls = sent.withLock { $0 }
            try #require(calls.count == 1)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let change = try decoder.decode(OmniTaskChange.self, from: calls[0])
            #expect(change.after.projectID == target.id && change.note == nil)
            #expect(change.after.estimatedMinutes == options.estimatedMinutes)
            #expect(change.execution?.destination?.folders == [folder.id])
            #expect(!String(decoding: calls[0], as: UTF8.self).contains(Sample.other))
            let row = try #require(MeetingActionLedger(home: book.home).rows.first)
            #expect(row.state == .bound && row.projectID == target.id && row.customerID == folder.id)
        }
    }
}

extension MeetingDispatchTests {
    @Test func verifiedCompletionAndReopenPreserveBothAnchors() async throws {
        try await CitationFixture.run { model, _, source in
            let meeting = try MeetingFixture.row()
            let (book, entry, existing) = try await prepare(model, library: source.id.library, row: meeting)
            for action in existing.preview.rows {
                let proposal = MeetingSubmission(preview: existing.preview, action: action,
                    destination: .local, version: model.plans.generation)
                try await proposal.submit(meeting: meeting, book: book, model: model, checkGrant: {}, verify: {})
            }
            let ledger = try MeetingActionLedger(home: book.home)
            let first = try #require(ledger.rows.min { $0.anchor.lineNumber < $1.anchor.lineNumber })
            let initial = try #require(model.plans.items.first { $0.reviewIdentity == first.reviewIdentity })
            let done = try PlanWorkflow.updating(initial, status: .done)
            try model.plans.save(done, replacing: initial)
            let revoked = OSAllocatedUnfairLock(initialState: false)
            let page = try await MeetingReconciliation.load(model: model, key: entry.id,
                meeting: meeting, book: book, checkGrant: {
                    guard !revoked.withLock({ $0 }) else { throw MeetingPolicy.unavailable }
                }, verifyEvent: {})
            #expect(page.states[first.id]?.desiredChecked == true)
            let expected = Sample.body.replacingOccurrences(of: "[ ] " + Sample.selected, with: "[x] " + Sample.selected)
            #expect(try page.preview(first.id).body == expected)
            revoked.withLock { $0 = true }
            await #expect(throws: (any Error).self) { try await page.writeCheckbox(first.id, model: model) }
            try MeetingBook.verify(entry)
            let approved = try await MeetingReconciliation.load(model: model, key: entry.id,
                meeting: meeting, book: book, checkGrant: {}, verifyEvent: {})
            try await approved.writeCheckbox(first.id, model: model)
            #expect(model.materialEntry(entry.id)?.doc.body == expected)
            let migrated = try MeetingActionLedger(home: book.home)
            #expect(Set(migrated.rows.map(\.id)) == Set(ledger.rows.map(\.id)))
            #expect(Set(migrated.rows.map(\.anchor.bodyDigest)) == [LibraryFormat.sha(Data(expected.utf8))])
            await #expect(throws: (any Error).self) { try await approved.writeCheckbox(first.id, model: model) }
            let current = try #require(model.plans.items.first { $0.id == initial.id })
            try model.plans.save(PlanWorkflow.updating(current, status: .todo), replacing: current)
            let reopened = try await MeetingReconciliation.load(model: model, key: entry.id,
                meeting: meeting, book: book, checkGrant: {}, verifyEvent: {})
            #expect(reopened.states[first.id]?.desiredChecked == false)
            try await reopened.writeCheckbox(first.id, model: model)
            #expect(model.materialEntry(entry.id)?.doc.body == Sample.body)
        }
    }
}

extension MeetingDispatchTests {
    @Test("跨进程写锁和未核实标记均阻止发送，清除后只允许一次", arguments: [false, true])
    func creationUsesHostLease(_ inProject: Bool) async throws {
        try await CitationFixture.run { model, _, source in
            let row = try MeetingFixture.row()
            let (book, entry, original) = try await prepare(model, library: source.id.library, row: row)
            let checkpoint = OmniWriteCheckpoint(home: book.home)
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let transfer = TaskTransfer(store: model.taskLinks, destination: OmniFocusBridge { _ in
                calls.withLock { $0 += OmniWritePolicy.one }
                #expect(throws: Problem.self) { try checkpoint.acquire() }
                return Sample.reply
            }, authorization: { model.omniRefresh.permit }, canAccess: { true })
            var options: MeetingProjectOptions?
            if inProject {
                var project = OmniCatalog.Project(id: Sample.recovered, name: Sample.other, folderID: nil, status: .active)
                project.repeating = false
                project.revisionDate = MeetingFixture.start
                let catalog = OmniCatalog(folders: [], projects: [project], taskIDs: [], parents: [:],
                    tags: [], plannedDates: [:], displayOnly: [], completionStates: [:], taskMeta: [:])
                try model.plans.mergeSnapshot(.init(items: [], catalog: catalog), links: [])
                options = MeetingProjectOptions(projectID: project.id)
            }
            let proposal = MeetingSubmission(preview: original.preview, action: original.action,
                destination: .omniFocus, version: model.plans.generation, projectOptions: options)
            let marker: Data
            do {
                let peer = try checkpoint.acquire()
                defer { withExtendedLifetime(peer) {} }
                await #expect(throws: Problem.self) {
                    try await proposal.submit(meeting: row, book: book, model: model, transfer: transfer,
                                              checkGrant: {}, verify: {})
                }
                #expect(calls.withLock { $0 } == .zero)
                #expect(TaskLinkStore(home: book.home).items.isEmpty)
                #expect(try MeetingActionLedger(home: book.home).rows.isEmpty)
                marker = try peer.reserve()
            }
            await #expect(throws: Problem.self) {
                try await proposal.submit(meeting: row, book: book, model: model, transfer: transfer,
                                          checkGrant: {}, verify: {})
            }
            #expect(calls.withLock { $0 } == .zero)
            #expect(TaskLinkStore(home: book.home).items.isEmpty)
            #expect(try MeetingActionLedger(home: book.home).rows.isEmpty)
            try checkpoint.acquire().clear(marker)
            try await proposal.submit(meeting: row, book: book, model: model, transfer: transfer,
                                      checkGrant: {}, verify: {})
            #expect(calls.withLock { $0 } == Sample.remaining)
            #expect(try checkpoint.acquire().pending() == nil)
            #expect(model.taskLinks.items.first?.remoteID == Sample.receipt)
            #expect(try MeetingActionLedger(home: book.home).rows.first?.key == entry.id)
        }
    }

    @Test("等待主线程期间改期或读取场次时撤权均停止发送", arguments: [false, true])
    func lateEventOrGrantChangePreventsDispatch(_ move: Bool) async throws {
        try await CitationFixture.run { model, _, source in
            let row = try MeetingFixture.row(MeetingFixture.start)
            let changed = try MeetingFixture.row(MeetingFixture.start, change: Sample.offset)
            let (book, entry, proposal) = try await prepare(model, library: source.id.library, row: row)
            let waiting = OSAllocatedUnfairLock(initialState: false)
            let revoked = OSAllocatedUnfairLock(initialState: false)
            let event = OSAllocatedUnfairLock(initialState: row)
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let transfer = TaskTransfer(store: model.taskLinks, destination: OmniFocusBridge { _ in
                calls.withLock { $0 += OmniWritePolicy.one }
                return Sample.reply
            }, authorization: { model.omniRefresh.permit }, canAccess: { true })
            await #expect(throws: TaskNotCreated.self) {
                try await proposal.submit(meeting: row, book: book, model: model, transfer: transfer, checkGrant: {
                    guard !revoked.withLock({ $0 }) else { throw MeetingPolicy.unavailable }
                    if model.taskLinks.items.contains(where: { $0.key == entry.id }) {
                        waiting.withLock { $0 = true }
                        if move { event.withLock { $0 = changed } }
                    }
                }, verify: {
                    guard event.withLock({ $0 }) == row else { throw MeetingActionPolicy.changed }
                    if !move && waiting.withLock({ $0 }) { revoked.withLock { $0 = true } }
                })
            }
            #expect(waiting.withLock { $0 })
            #expect(move || revoked.withLock { $0 })
            #expect(calls.withLock { $0 } == .zero)
            #expect(TaskLinkStore(home: book.home).items.isEmpty)
            #expect(try MeetingActionLedger(home: book.home).rows.isEmpty)
        }
    }
}
