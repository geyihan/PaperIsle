import Foundation
import IsleCore
import IsleStorage
import JavaScriptCore
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("结案笔记与独立的项目完成确认", .serialized)
struct CloseoutCompletionTests {
    enum Failure: CaseIterable, Sendable {
        case rejected, lostReceipt, wrongReceipt, stillActive, olderProject, added, removed, reopened, revised
        case missingDate, changedDate, newHistory
    }

    enum BridgeReply: String, CaseIterable, Sendable {
        case unavailable = #"{"failure":"unavailable"}"#
        case permission = #"{"failure":"permission"}"#
        case partial = #"{"failure":"partial"}"#
        case mixed = #"{"failure":"unavailable","id":"work"}"#
        case duplicate = #"{"failure":"unavailable","failure":"partial"}"#
        case duplicateID = #"{"id":"work","id":"work"}"#
    }

    enum Conflict: CaseIterable, Sendable {
        case note, report, unlinked, excluded, reauthorized, revokedOnDisk, checkpoint, waiting, sop, meeting, replaced, taskLink
    }

    enum Binding: CaseIterable, Sendable {
        case movedFromInbox, oldBranch, receiptOnly, backlinkOnly, instanceOnly, localOnly, wrongOccurrence
        case matching, unrelated, restored, newHistory
    }

    private enum Sample {
        static let project = ActionFixture.facet
        static let finished = "finished", dropped = "dropped", extra = "extra"
        static let history = finished + ".1", unrelatedHistory = extra + ".1"
        static let timeout = DispatchTimeInterval.seconds(10)
        static let clockOffset: TimeInterval = 1
        static let submillisecond: TimeInterval = 0.0001
        static let oldFolder = "prior-customer", other = "other-project"
        static let modified = OmniActionFixture.revision
        static let changed = modified + 1
        static let older = modified - 1
        static let title = "仅本机核对的结案摘要"
        static let summary = "仅本机保存的交付结论"
        static let task = "不发送给宿主的成员标题"
        static let edited = "另一窗口修订后的内容"
        static let action = MeetingNotePolicy.actions + "\n- [ ] " + task

        static func snapshot(_ status: OmniCatalog.ProjectStatus, failure: Failure? = nil,
                             historyID: String? = nil) throws -> Data {
            typealias Row = [String: Any]
            let directory: Row = ["id": project.id, "name": project.name, "folderID": NSNull(),
                                  "status": status.rawValue, "repeating": false,
                                  "revisionDate": failure == .olderProject ? older : modified]
            func item(_ id: String, _ state: TaskLinkStatus, revision: Int64 = Sample.modified) -> Row {
                let completedAt = failure == .changedDate ? changed : modified
                let terminal: Any = state == .completed && failure != .missingDate ? completedAt as Any : NSNull()
                let facet: Row = ["id": project.id, "path": project.path]
                return ["id": id, "title": task, "project": facet,
                        "tags": [], "planned": NSNull(), "due": NSNull(), "completed": terminal,
                        "status": state.rawValue, "parentID": NSNull(), "displayOnly": false,
                        "completionState": ["repeating": false, "past": false, "modified": revision] as Row]
            }
            var items = [item(finished, failure == .reopened ? .open : .completed,
                              revision: failure == .revised ? changed : modified)]
            if failure != .removed { items.append(item(dropped, .dropped)) }
            if failure == .added { items.append(item(extra, .completed)) }
            let outsideID: String? = failure == .newHistory ? history : historyID
            if let outside = outsideID {
                var copy = item(outside, .completed)
                copy["project"] = NSNull()
                copy["completionState"] = ["repeating": false, "past": true, "modified": modified] as Row
                items.append(copy)
            }
            return try JSONSerialization.data(withJSONObject: [
                "folders": [], "folderCount": 0, "projects": [directory], "projectCount": 1,
                "tags": [], "tagCount": 0, "items": items, "count": items.count
            ] as Row)
        }

        // Evaluate the real change expression against a separate in-memory
        // project. The Swift request cannot supply the host's revision.
        static func native(_ input: Data, stale: Bool) throws -> Data {
            let context = try #require(JSContext())
            context.evaluateScript(#"""
            const node = {id:{primaryKey:'\#(project.id)'}, name:'\#(project.name)', parentFolder:null,
                modified:new Date(\#(modified)), status:'active', repetitionRule:null, task:{repetitionRule:null}}
            const Project = {Status:{Active:'active',Done:'done',Dropped:'dropped'}, byIdentifier:id=>node}
            const member = {project:null, containingProject:node, repetitionRule:null, isPastOccurrence:false,
                modified:new Date(\#(modified)), completed:true, completionDate:new Date(\#(modified))}
            const flattenedTasks = [
                {...member, id:{primaryKey:'\#(finished)'}},
                {...member, id:{primaryKey:'\#(dropped)'}, completed:false, completionDate:null,
                 dropDate:new Date(\#(modified)), modified:new Date(\#(stale ? changed : modified))}
            ]
            """#)
            context.evaluateScript(ProjectChange.expression)
            let change = try #require(context.objectForKeyedSubscript("change"))
            let request = try JSONSerialization.jsonObject(with: input)
            let reply = try #require(change.call(withArguments: [request])?.toString())
            let status = context.evaluateScript("node.status")?.toString()
            try #require(context.exception == nil)
            #expect(status == (stale ? OmniCatalog.ProjectStatus.active : .done).rawValue)
            return Data(reply.utf8)
        }
    }

    private struct Host: Sendable {
        enum Event: Sendable { case write, read }
        let failure: Failure?
        private let events = OSAllocatedUnfairLock(initialState: [Event]())
        var history: [Event] { events.withLock { $0 } }
        init(_ failure: Failure? = nil) { self.failure = failure }

        @MainActor func confirm(_ id: UUID, note: CloseoutSession, model: Workspace,
                                duringRead: @escaping @Sendable () throws -> Void = {}) async throws {
            try await note.confirmCompletion(id, in: model, transport: { bytes in
                events.withLock { $0.append(.write) }
                let text = String(decoding: bytes, as: UTF8.self)
                for excluded in [Sample.title, Sample.summary, Sample.task, Sample.history, "completedAt", "knownOccurrences"] {
                    #expect(!text.contains(excluded))
                }
                let reply = try Sample.native(bytes, stale: failure == .rejected)
                if failure == .lostReceipt { throw CancellationError() }
                if failure == .wrongReceipt { return try JSONEncoder().encode(["id": Sample.extra]) }
                return reply
            }, reader: OmniPlanReader {
                events.withLock { $0.append(.read) }
                try duringRead()
                return try Sample.snapshot(failure == .stillActive ? .active : .done, failure: failure)
            })
        }
    }

    private func prepare(_ model: Workspace, linked: Bool = true) async throws -> CloseoutSession {
        let reader = OmniPlanReader { try Sample.snapshot(.active) }
        let store = model.plans
        try store.mergeSnapshot(try await reader.readSnapshot(), links: model.taskLinks.items)
        let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: .now),
                                    filter: .init(project: .project(Sample.project.id)))
        let input = try DeliveryInput(store: store, shelves: model.shelves, context: context)
        var draft = DeliveryDraft()
        draft.external.summary = Sample.summary
        let report = try input.load().report(draft, asOf: input.opened)
        let entry = ReportEntry(context: context, source: input.source, content: .delivery(draft),
                                snapshot: report.markdown)
        let book = try ReportArchive(home: model.files.home).save(entry, id: UUID(), expected: nil, checkpoint: true)
        let note = try await CloseoutSession.prepare(input: input, draft: draft, approved: report, book: book,
                                                     permit: model.omniRefresh.permit, model: model)
        note.title = Sample.title
        if linked {
            try await note.save(in: model)
            try await note.link(in: model)
        }
        return note
    }

    private func checkNote(_ note: CloseoutSession, _ model: Workspace, edited: Bool = false) throws {
        let saved = try #require(note.saved)
        let library = try LibraryStore.load(at: model.files.myLibrary)
        let matches = library.documents.filter { $0.id == note.source.key.document }
        #expect(matches.map(\.title) == [Sample.title])
        #expect(matches.map(\.body) == [edited ? Sample.edited : saved.document.body])
        if !edited { #expect(library.revision == saved.revision) }
        #expect(!note.busy)
    }

    @Test func saveAssociationAndSingleUseConfirmationAreIndependent() async throws {
        try await SOPFixture.run { model, _ in
            let note = try await prepare(model, linked: false)
            let checkpoint = OmniWriteCheckpoint(home: model.files.home)
            await #expect(throws: (any Error).self) { try await note.prepareCompletion(in: model) }
            try await note.save(in: model)
            await #expect(throws: (any Error).self) { try await note.prepareCompletion(in: model) }
            try await note.link(in: model)
            #expect(note.completion == nil && note.completionResult == nil)
            let generation = model.plans.generation
            let host = Host()
            let cancelled = try await note.prepareCompletion(in: model)
            note.cancelCompletion(cancelled.id)
            #expect(note.completion == nil)
            await #expect(throws: (any Error).self) { try await host.confirm(cancelled.id, note: note, model: model) }
            let proposal = try await note.prepareCompletion(in: model)
            #expect(note.completion?.id == proposal.id && proposal.id != cancelled.id)
            await #expect(throws: (any Error).self) { try await host.confirm(cancelled.id, note: note, model: model) }
            #expect(note.completion?.id == proposal.id)
            #expect(proposal.change.kind == .complete && proposal.change.id == Sample.project.id)
            let exit = try #require(proposal.change.exit)
            #expect(exit.dropped == [Sample.finished: false, Sample.dropped: true])
            #expect(exit.revisions == [Sample.finished: Sample.modified, Sample.dropped: Sample.modified])
            #expect(throws: Problem.self) { try ProjectChange(proposal.change.project, kind: .drop, exit: exit) }
            #expect(try checkpoint.pending() == nil)
            #expect(host.history.isEmpty && model.plans.generation == generation)
            try await host.confirm(proposal.id, note: note, model: model)
            #expect(note.completionResult == .verified && note.completion == nil)
            #expect(model.plans.catalog?.projects.first?.status == .done)
            #expect(model.plans.generation != generation && !model.omniRefresh.requiresRefresh)
            #expect(model.plans.projectDocuments[Sample.project.id] == [note.source.key])
            #expect(try checkpoint.pending() == nil)
            await #expect(throws: (any Error).self) { try await host.confirm(proposal.id, note: note, model: model) }
            #expect(host.history == [.write, .read])
            try checkNote(note, model)
        }
    }

    @Test func openLocalWorkOutsideTheReportStillBlocksProjectCompletion() async throws {
        try await SOPFixture.run { model, _ in
            let local = PlanItem(title: Sample.task, status: .doing, project: Sample.project)
            try model.plans.save(local, replacing: nil)
            let note = try await prepare(model)
            try #require(note.source.context.filter.sources == .omni)
            let generation = model.plans.generation
            await #expect(throws: Problem.self) { try await note.prepareCompletion(in: model) }
            #expect(note.completion == nil && model.plans.generation == generation)
            #expect(model.plans.items.first(where: { $0.id == local.id })?.status == .doing)
            #expect(try OmniWriteCheckpoint(home: model.files.home).pending() == nil)
            try checkNote(note, model)
        }
    }

    @Test func strictExitRequiresActiveNonRepeatingProjectAndUniqueTerminalMembers() throws {
        var member = ActionFixture.item(Sample.finished)
        member.status = .done
        member.completed = ActionFixture.now
        let catalog = ActionFixture.catalog([member])
        let project = try #require(catalog.projects.first)
        func exit(_ rows: [PlanItem], _ directory: OmniCatalog) throws -> ProjectExit {
            try ProjectExit(project: project, items: rows, catalog: directory, closeout: true)
        }
        for status in [OmniCatalog.ProjectStatus.onHold, .done, .dropped] {
            var inactive = project
            inactive.status = status
            let directory = OmniCatalog(folders: [], projects: [inactive], taskIDs: [], parents: [:])
            #expect(throws: Problem.self) {
                try ProjectExit(project: inactive, items: [], catalog: directory, closeout: true)
            }
        }
        for repeating in [true, nil] as [Bool?] {
            var changed = project
            changed.repeating = repeating
            let directory = OmniCatalog(folders: [], projects: [changed], taskIDs: [], parents: [:])
            #expect(throws: Problem.self) {
                try ProjectExit(project: changed, items: [], catalog: directory, closeout: true)
            }
        }
        for state in [OmniCatalog.CompletionState(repeating: true, past: false, modified: Sample.modified),
                      .init(repeating: false, past: true, modified: Sample.modified),
                      .init(repeating: false, past: false, modified: nil),
                      .init(repeating: false, past: false, modified: .zero)] {
            var changed = catalog
            changed.completionStates?[Sample.finished] = state
            #expect(throws: Problem.self) { try exit([member], changed) }
        }
        let local = PlanItem(title: Sample.task, project: Sample.project)
        #expect(throws: Problem.self) { try exit([member, local], catalog) }
        #expect(throws: Problem.self) { try exit([member, member], catalog) }
        #expect(throws: Problem.self) { try exit([], catalog) }
        let unrelated = PlanItem(title: Sample.task)
        _ = try exit([member, unrelated], catalog)
        var undated = member
        undated.completed = nil
        #expect(throws: Problem.self) { try exit([undated], catalog) }
        member.missing = true
        #expect(throws: Problem.self) { try exit([member], catalog) }
        member.missing = false
        member.status = .todo
        member.completed = nil
        #expect(throws: Problem.self) { try exit([member], catalog) }
    }

    private func conflict(_ change: Conflict, note: CloseoutSession, model: Workspace, source: EntryKey) async throws {
        let store = model.plans, home = model.files.home, project = Sample.project.id
        switch change {
        case .note:
            let entry = try #require(model.materialEntry(note.source.key))
            var document = entry.doc
            document.body = Sample.edited
            _ = try LibraryStore.save(document, in: entry.library)
        case .report:
            let archive = ReportArchive(home: home)
            let journal = try archive.read(note.source.book)
            var next = journal.current
            next.id = UUID()
            _ = try archive.save(next, id: journal.id, expected: journal.revision, checkpoint: true)
        case .unlinked:
            try store.setProjectDocument(note.source.key, projectID: project, linked: false, version: store.generation)
        case .excluded:
            var preferences = store.preferences
            preferences.workScope = .init(excludedProjects: [project])
            try store.configure(preferences)
        case .reauthorized:
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            try #require(!note.source.permit.current && model.omniRefresh.permit.current)
        case .revokedOnDisk:
            var settings = try LocalState.read(from: model.files.settings)
            settings.extensions = nil
            try settings.save(to: model.files.settings)
            try #require(note.source.permit.current)
        case .checkpoint:
            _ = try OmniWriteCheckpoint(home: home).acquire().reserve()
        case .waiting:
            let record = AwaitRecord(token: UUID(), source: Sample.finished, instance: UUID(),
                modified: Sample.modified, project: project, parent: nil, tag: ActionFixture.wait.id,
                follow: CompleteAwaitTests.follow, titleDigest: AwaitRecord.digest(Sample.task),
                documents: [], started: ActionFixture.now)
            try AwaitJournal(home: home).change(nil, to: record)
        case .sop:
            let entry = try #require(model.materialEntry(source))
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let journal = SOPJournal(home: home)
            let run = try journal.begin(journal.read(), preview: preview, project: project,
                                        selection: Set(preview.outline.nodes.map(\.id)), model: model)
            _ = try journal.reserve(run, preview: preview, model: model)
        case .meeting, .replaced:
            let meeting = try MeetingFixture.row()
            let action = try #require(try MeetingActionLocator.parse(Sample.action).first)
            let bound = change == .replaced
            let binding = MeetingActionBinding(occurrence: meeting.id, key: source, anchor: action.anchor,
                task: .remote(linkID: UUID(), remoteID: bound ? Sample.finished : nil), projectID: project,
                folderPath: [], reviewIdentity: bound ? UUID() : nil, state: bound ? .bound : .reserved)
            _ = try MeetingActionLedger(home: home).insert(binding)
        case .taskLink:
            try model.taskLinks.reserve(id: UUID(), key: source, anchor: nil, title: Sample.task)
        }
    }

    @Test(arguments: Conflict.allCases)
    func changesAndUnresolvedOperationsBlockApprovalAndReopening(_ change: Conflict) async throws {
        try await SOPFixture.run { model, entry in
            let note = try await prepare(model)
            let proposal = try await note.prepareCompletion(in: model)
            let host = Host()
            try await conflict(change, note: note, model: model, source: entry.id)
            let generation = model.plans.generation
            let links = model.plans.projectDocuments
            let checkpoint = OmniWriteCheckpoint(home: model.files.home)
            let marker = try checkpoint.pending()
            await #expect(throws: (any Error).self) { try await host.confirm(proposal.id, note: note, model: model) }
            await #expect(throws: (any Error).self) { try await note.prepareCompletion(in: model) }
            #expect(host.history.isEmpty && note.completionResult == nil)
            #expect(model.plans.generation == generation && model.plans.projectDocuments == links)
            #expect(try checkpoint.pending() == marker)
            try checkNote(note, model, edited: change == .note)
        }
    }

    @Test(arguments: [false, true])
    func fileChangeOnAutomationQueueStopsDispatchOrWithholdsReadback(afterWrite: Bool) async throws {
        try await SOPFixture.run { model, _ in
            let note = try await prepare(model)
            let proposal = try await note.prepareCompletion(in: model)
            let generation = model.plans.generation
            let entry = try #require(model.materialEntry(note.source.key))
            let library = entry.library, document = entry.doc
            let host = Host()
            // The outer hook runs on the serial lane immediately before the
            // production guard. No sleeps or timing-dependent races.
            await #expect(throws: (any Error).self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    guard afterWrite == !host.history.isEmpty else { return }
                    var edited = document
                    edited.body = Sample.edited
                    _ = try LibraryStore.save(edited, in: library)
                }) {
                    try await host.confirm(proposal.id, note: note, model: model)
                }
            }
            #expect(host.history == (afterWrite ? [.write] : []))
            #expect(note.completionResult == (afterWrite ? .unknown : nil))
            #expect(model.plans.generation == generation && model.omniRefresh.requiresRefresh == afterWrite)
            let marker = try OmniWriteCheckpoint(home: model.files.home).pending()
            #expect((marker != nil) == afterWrite)
            try checkNote(note, model, edited: true)
        }
    }

    @Test(arguments: [false, true])
    func editorChangeBeforeDraftCheckpointStopsDispatch(afterWrite: Bool) async throws {
        try await SOPFixture.run { model, _ in
            let note = try await prepare(model)
            let proposal = try await note.prepareCompletion(in: model)
            let generation = model.plans.generation, host = Host()
            let entry = try #require(model.materialEntry(note.source.key))
            let ready = AsyncStream<Void>.makeStream()
            let gate = DispatchSemaphore(value: .zero)
            let job = Task { @MainActor in
                defer { ready.continuation.finish() }
                try await OmniAutomation.checkingBeforeDispatch({
                    guard afterWrite == !host.history.isEmpty else { return }
                    ready.continuation.yield()
                    guard gate.wait(timeout: .now() + Sample.timeout) == .success else {
                        Issue.record("等待结案出队复核超时")
                        throw CloseoutUI.completionBlocked
                    }
                }) {
                    try await host.confirm(proposal.id, note: note, model: model)
                }
            }
            defer { job.cancel(); gate.signal() }
            var events = ready.stream.makeAsyncIterator()
            let entered: Void? = await events.next()
            guard entered != nil else {
                try await job.value
                Issue.record("结案未经过自动化队列")
                return
            }
            model.edit(entry, opening: .background)
            let tab = try #require(model.editor(for: entry.id))
            defer { model.releaseEditor(tab) }
            await tab.pauseOrganization()
            tab.input.body = Sample.edited
            try #require(tab.hasEdits && tab.needsDecision)
            gate.signal()
            await #expect(throws: Problem.self) { try await job.value }
            #expect(try DraftStore.load(home: model.files.home).items.isEmpty)
            #expect(tab.input.body == Sample.edited)
            #expect(host.history == (afterWrite ? [.write] : []))
            #expect(note.completionResult == (afterWrite ? .unknown : nil))
            #expect(model.plans.generation == generation && model.omniRefresh.requiresRefresh == afterWrite)
            let marker = try OmniWriteCheckpoint(home: model.files.home).pending()
            #expect((marker != nil) == afterWrite)
            try checkNote(note, model)
        }
    }

    @Test(arguments: Binding.allCases)
    func verifyEveryPathToMeetingMembership(_ scenario: Binding) async throws {
        try await SOPFixture.run { model, entry in
            let home = model.files.home, meeting = try MeetingFixture.row()
            let book = try await MeetingBook(home: home).save(meeting, library: entry.library.id,
                                                             folder: nil, model: model, verify: {})
            let key = try #require(book[meeting]?.key)
            let link = UUID()
            try model.taskLinks.reserve(id: link, key: key, anchor: nil, title: Sample.task)
            try model.taskLinks.bind(id: link, remoteID: Sample.finished)
            if scenario == .restored {
                try model.taskLinks.refresh(key: key, statuses: [Sample.finished: .missing])
            }
            let local = PlanItem(title: Sample.task, status: .done, completed: ActionFixture.now,
                                 key: key, project: Sample.project)
            try model.plans.save(local, replacing: nil)
            let note = try await prepare(model)
            let member = try #require(model.plans.items.first { $0.remoteID == Sample.finished })
            let proposal = try await note.prepareCompletion(in: model)
            let action = try #require(try MeetingActionLocator.parse(Sample.action).first)
            let occurrence = scenario == .wrongOccurrence ? try MeetingFixture.row(MeetingFixture.start).id : meeting.id
            var binding = MeetingActionBinding(occurrence: occurrence, key: key, anchor: action.anchor,
                task: .remote(linkID: link, remoteID: Sample.finished), projectID: Sample.project.id,
                folderPath: [], reviewIdentity: member.reviewIdentity, state: .bound)
            switch scenario {
            case .movedFromInbox:
                binding.projectID = nil
                binding.folderPath = nil
                binding.reviewIdentity = nil
            case .oldBranch:
                binding.folderPath = [Sample.oldFolder]
                binding.customerID = Sample.oldFolder
            case .matching, .wrongOccurrence, .restored, .newHistory: break
            case .receiptOnly, .backlinkOnly, .instanceOnly, .localOnly, .unrelated:
                binding.projectID = Sample.other
                binding.reviewIdentity = scenario == .instanceOnly ? member.reviewIdentity : nil
                binding.task = scenario == .localOnly ? .local(id: local.id) :
                    .remote(linkID: scenario == .backlinkOnly ? link : UUID(),
                            remoteID: scenario == .receiptOnly ? Sample.finished : Sample.extra)
            }
            _ = try MeetingActionLedger(home: home).insert(binding)
            if scenario == .restored {
                let store = model.plans
                let observed = try #require(model.taskLinks.items.first(where: { $0.id == link })?.observedAt)
                let catalog = try #require(store.catalog)
                for synced in [observed, observed.addingTimeInterval(-Sample.clockOffset)] {
                    let check = try CloseoutCompletionMeetings(project: Sample.project.id, items: store.items,
                        links: model.taskLinks.items, work: store.preferences.workScope, catalog: catalog, lastSync: synced)
                    #expect(throws: Problem.self) { try check.verify(home: home) }
                }
            }
            let host = Host(scenario == .newHistory ? .newHistory : nil)
            if scenario == .matching || scenario == .unrelated || scenario == .restored {
                try await host.confirm(proposal.id, note: note, model: model)
                #expect(host.history == [.write, .read] && note.completionResult == .verified)
            } else if scenario == .newHistory {
                let generation = model.plans.generation
                await #expect(throws: Problem.self) { try await host.confirm(proposal.id, note: note, model: model) }
                #expect(host.history == [.write, .read] && note.completionResult == .unknown)
                #expect(model.plans.generation == generation && model.omniRefresh.requiresRefresh)
                #expect(model.plans.items.first(where: { $0.id == member.id }) == member)
                let current = try MeetingActionLedger(home: home)
                #expect(current[binding.id] == binding)
                #expect(try OmniWriteCheckpoint(home: home).pending() != nil)
            } else {
                await #expect(throws: Problem.self) { try await host.confirm(proposal.id, note: note, model: model) }
                #expect(host.history.isEmpty && note.completionResult == nil)
                #expect(try OmniWriteCheckpoint(home: home).pending() == nil)
            }
            try checkNote(note, model)
        }
    }

    @Test func changedDuringReadWithholdsSuccessfulSnapshot() async throws {
        try await SOPFixture.run { model, _ in
            let note = try await prepare(model)
            let proposal = try await note.prepareCompletion(in: model)
            let generation = model.plans.generation, host = Host()
            let entry = try #require(model.materialEntry(note.source.key))
            let document = entry.doc, library = entry.library
            await #expect(throws: Problem.self) {
                try await host.confirm(proposal.id, note: note, model: model) {
                    var edited = document
                    edited.body = Sample.edited
                    _ = try LibraryStore.save(edited, in: library)
                }
            }
            #expect(host.history == [.write, .read] && note.completionResult == .unknown)
            #expect(model.plans.generation == generation && model.omniRefresh.requiresRefresh)
            try checkNote(note, model, edited: true)
        }
    }

    @Test func postReadFileVerificationRunsOffMainBeforeMerging() async throws {
        try await SOPFixture.run { model, _ in
            let generation = model.plans.generation
            let didCheck = OSAllocatedUnfairLock(initialState: false)
            await #expect(throws: Problem.self) {
                try await OmniPlanSync.run(.manual, store: model.plans, preferences: { model.extensions },
                    reader: OmniPlanReader { try Sample.snapshot(.done) }, verifyingWrite: true,
                    permit: model.omniRefresh.permit, verifyReadbackFiles: {
                        #expect(!Thread.isMainThread)
                        didCheck.withLock { $0 = true }
                        throw CloseoutUI.completionPending
                    }, links: model.verifiedOmniLinks)
            }
            #expect(didCheck.withLock { $0 })
            #expect(model.plans.generation == generation)
        }
    }

    @Test(arguments: [false, true])
    func millisecondPrecisionAndSafeHistoryReadback(known: Bool) async throws {
        try await SOPFixture.run { model, _ in
            let historyID = known ? Sample.history : Sample.unrelatedHistory
            let initial = try await OmniPlanReader { try Sample.snapshot(.active, historyID: Sample.history) }.readSnapshot()
            try model.plans.mergeSnapshot(initial, links: [])
            var items = model.plans.items
            let index = try #require(items.firstIndex(where: { $0.remoteID == Sample.finished }))
            let date = try #require(items[index].completed)
            items[index].completed = date.addingTimeInterval(Sample.submillisecond)
            let project = try #require(initial.catalog.projects.first)
            let exit = try ProjectExit(project: project, items: items, catalog: initial.catalog, closeout: true)
            let bytes = try OmniAutomation.Clock.encode(exit)
            let request = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            #expect(Set(request.keys) == ["dropped", "revisions"])
            let reply = try await OmniPlanReader { try Sample.snapshot(.done, historyID: historyID) }.readSnapshot()
            try exit.verify(reply, project: project.id)
        }
    }

    @Test(arguments: BridgeReply.allCases)
    func onlyConfirmedUnsentBridgeFailureAllowsNewConfirmation(_ reply: BridgeReply) async throws {
        try await SOPFixture.run { model, _ in
            let note = try await prepare(model)
            let proposal = try await note.prepareCompletion(in: model)
            let generation = model.plans.generation
            let transport: OmniTaskWriter.Transport = { _ in Data((reply.rawValue + "\n").utf8) }
            let reader = OmniPlanReader {
                Issue.record("异常回执不得触发回读")
                throw OmniSafety.unknown
            }
            await #expect(throws: Problem.self) {
                try await note.confirmCompletion(proposal.id, in: model, transport: transport, reader: reader)
            }
            let uncertain = reply != .unavailable
            let marker = try OmniWriteCheckpoint(home: model.files.home).pending()
            #expect((marker != nil) == uncertain && model.omniRefresh.requiresRefresh == uncertain)
            #expect(note.completionResult == (uncertain ? .unknown : nil))
            #expect(model.plans.generation == generation)
            if uncertain {
                await #expect(throws: Problem.self) { try await note.prepareCompletion(in: model) }
            } else {
                let fresh = try await note.prepareCompletion(in: model)
                #expect(fresh.id != proposal.id)
                note.cancelCompletion(fresh.id)
            }
            try checkNote(note, model)
        }
    }

    @Test(arguments: Failure.allCases)
    func rejectedOrUnverifiedWritesRetainNoteAndNeverReplay(_ failure: Failure) async throws {
        try await SOPFixture.run { model, _ in
            let note = try await prepare(model)
            let proposal = try await note.prepareCompletion(in: model)
            let host = Host(failure)
            let generation = model.plans.generation
            let links = model.plans.projectDocuments
            let original = model.plans.items
            await #expect(throws: (any Error).self) { try await host.confirm(proposal.id, note: note, model: model) }
            await #expect(throws: (any Error).self) { try await host.confirm(proposal.id, note: note, model: model) }
            let uncertain = failure != .rejected
            let checkpoint = try OmniWriteCheckpoint(home: model.files.home).pending()
            #expect((checkpoint != nil) == uncertain && model.omniRefresh.requiresRefresh == uncertain)
            #expect(note.completionResult == (uncertain ? .unknown : nil))
            #expect(model.plans.generation == generation && model.plans.projectDocuments == links)
            #expect(model.plans.items == original)
            #expect(model.plans.catalog?.projects.first?.status == .active)
            let readback = ![Failure.rejected, .lostReceipt, .wrongReceipt].contains(failure)
            #expect(host.history == (readback ? [.write, .read] : [.write]))
            try checkNote(note, model)
        }
    }
}
