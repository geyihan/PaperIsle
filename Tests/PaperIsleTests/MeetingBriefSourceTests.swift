import Foundation
import IsleCore
import IsleStorage
import Testing
import os
@testable import PaperIsle

@Suite("会前简报的纪要归属与结论出处")
struct MeetingBriefSourceTests {
    private typealias Index = MeetingBriefSourceIndex
    private typealias Extractor = MeetingBriefSourceExtractor
    private typealias Budget = MeetingBriefSourceBudget
    private typealias Note = MeetingNotePolicy

    private enum Sample {
        static let library = "合成纪要库", title = Note.header + "2099-12-31 同名评审"
        static let decision = "保留原样稿 𠮷 e\u{301}", second = "分批复核", taskTitle = "登记样稿"
        static let lineBreak = "\r\n", firstLine = 1
        static let body = [Note.discussion, second, Note.result, decision, Note.actions,
                           MarkdownFormat.task.rawValue + taskTitle, Note.materials].joined(separator: lineBreak)
        static let folder = "sample-folder", other = "other-folder", child = "child-folder"
        static let project = "sample-project", nested = "nested-project", outside = "other-project"
        static let unknown = "unknown-project", customerName = "示例客户", projectName = "示例项目"
        static let remote = "sample-task"
        static let segment = Segment(locator: "第 1 页", text: second)
        static let file = Source(name: "合成资料.txt", digest: LibraryFormat.sha(Data(segment.text.utf8)),
                                 segments: [segment])
        static let tableHeader = ["| 样本 |", "| --- |"], cell = "| 表内文字 |"
        static let gridBoundary = [MarkdownTablePolicy.maxRows - firstLine, MarkdownTablePolicy.maxRows,
                                   MeetingActionPolicy.limit]
        static let literalStrike = #"\~\~保留原样\~\~"#
        static let suppressed = ["~~已撤销~~", "- 部分~~删除~~的结论", "1. ~~撤回~~"]
        static let hiddenHeading = ["<!--", "### 草案", "-->"]
        static let visibleHeading = "### 补充"
        static let codeHeading = "    ## 示例", inlineExample = "示例 `<!--`"
        static let byte = 1
        static let scope = OmniCustomerScope(folderID: folder, sources: .all)
        static let catalog: OmniCatalog = {
            let folders = [folder, other, child].map {
                OmniCatalog.Folder(id: $0, name: customerName, parentID: $0 == child ? folder : nil)
            }
            let projects = [(project, folder), (nested, child), (outside, other)].map { id, parent in
                var row = OmniCatalog.Project(id: id, name: projectName, folderID: parent, status: .active)
                row.revisionDate = MeetingFixture.start
                row.repeating = false
                return row
            }
            return OmniCatalog(folders: folders, projects: projects, taskIDs: [], parents: [:])
        }()

        static func task(in projectID: String, key: EntryKey? = nil) -> PlanItem {
            PlanItem(title: taskTitle, key: key, project: .init(id: projectID, path: [customerName, projectName]))
        }
    }

    private struct Fixture {
        let home: URL
        let note: MeetingNote
        let shelf: Shelf
        let document: Document
        var key: EntryKey { note.key }

        init(home: URL, saved: Bool) throws {
            self.home = home
            let library = try LibraryStore.create(at: home.appending(path: Sample.library), name: Sample.library)
            var record = try MeetingNote(MeetingFixture.row(), library: library, folder: nil)
            let book = try MeetingBook(home: home).publish(record)
            let doc = Document(id: record.key.document, title: Sample.title, body: Sample.body)
            let current = try LibraryStore.save(doc, in: library)
            if saved {
                record.draft = nil
                _ = try book.publish(record)
            }
            note = record
            shelf = Shelf(library: current, mode: .readOnly)
            document = try #require(current.documents.first { $0.id == doc.id })
        }

        func index(_ documents: [String: [EntryKey]]? = nil, customer: OmniCustomerScope = Sample.scope,
                   work: PlanWorkScope = .init(), catalog: OmniCatalog = Sample.catalog,
                   items: [PlanItem] = [], links: [TaskLink] = [], lastSync: Date? = MeetingFixture.start,
                   shelves: [Shelf]? = nil, blocked: Set<UUID> = [], omitting occurrence: String? = nil,
                   checkAccess: @Sendable () throws -> Void = {}) throws -> Index {
            try Index(home: home, customer: customer, catalog: catalog, work: work,
                      documents: documents ?? [Sample.project: [key]], items: items, links: links,
                      lastSync: lastSync, shelves: shelves ?? [shelf], blocked: blocked, omitting: occurrence,
                      checkAccess: checkAccess)
        }
    }

    enum GrantCheck: Int, CaseIterable, Sendable {
        case admission = 1, beforeLibrary, afterLibrary
    }

    @Test(arguments: GrantCheck.allCases)
    func lostGrantNeverBecomesAnEmptyHistory(_ phase: GrantCheck) throws {
        enum Revoked: Error { case grant }
        try isolated { (f: Fixture) throws -> Void in
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            #expect(throws: Revoked.self) {
                try f.index(checkAccess: {
                    let current = calls.withLock { count in count += 1; return count }
                    if current == phase.rawValue { throw Revoked.grant }
                })
            }
            #expect(calls.withLock { $0 } == phase.rawValue)
        }
    }

    private func isolated(saved: Bool = true, _ run: (Fixture) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try run(Fixture(home: home, saved: saved))
    }

    @Test func onlyRegisteredNotesKeepTheirRealEditionAndOccurrence() throws {
        try isolated { (f: Fixture) throws -> Void in
            let copy = Document(title: f.document.title, body: f.document.body)
            let current = try LibraryStore.save(copy, in: f.shelf.library)
            let other = EntryKey(library: current.id, document: copy.id)
            let shelf = Shelf(library: current, mode: f.shelf.mode)
            let page = try f.index([Sample.project: [other, f.key], Sample.nested: [f.key]], shelves: [shelf])
            #expect(page.rows.map(\.id) == [f.key])
            #expect(page.excluded == [f.key])
            let row = try #require(page.rows.first)
            #expect(row.occurrence == f.note.occurrence)
            #expect(row.projectIDs == [Sample.project, Sample.nested])
            #expect(row.modified == f.document.modified && row.title == f.document.title)
            #expect(row.citation.matches(Entry(library: current, mode: shelf.mode, doc: f.document)))
            #expect(row.decisions.map(\.text) == [Sample.decision])
            #expect(try f.index([Sample.project: [other]], shelves: [shelf]).rows.isEmpty)
            try page.check()
        }
    }

    @Test func omitOnlyTheRequestedOccurrenceAndProtectUnsavedEdits() throws {
        try isolated { (f: Fixture) throws -> Void in
            let other = try MeetingFixture.row(MeetingFixture.start)
            let current = try f.index(omitting: f.note.occurrence)
            #expect(current.rows.isEmpty && current.excluded == [f.key])
            #expect(try f.index(omitting: other.id).rows.map(\.id) == [f.key])
            #expect(throws: Problem.self) { try f.index(omitting: Sample.title) }
            let edit = try DraftRecord(id: UUID(), library: f.shelf.library, original: f.document,
                                      existing: true, folderID: nil, title: f.document.title, body: Sample.second,
                                      tags: String(), attributes: [], fileNames: [], removedNames: [])
            let drafts = try DraftStore.load(home: f.home).saving(edit)
            #expect(try f.index().rows.isEmpty)
            try drafts.verifyArchiveSnapshot(in: f.home)
        }
    }

    @Test func everyProjectMustBelongToTheCurrentSelection() throws {
        try isolated { (f: Fixture) throws -> Void in
            let alias = EntryKey(library: UUID(), document: f.key.document)
            let shared = [Sample.project: [f.key], Sample.nested: [f.key]]
            let single = OmniCustomerScope(folderID: Sample.folder, projectID: Sample.project, sources: .all)
            let hidden = PlanWorkScope(excludedProjects: [Sample.nested])
            let rejected: [[String: [EntryKey]]] = [
                [:], [Sample.project: [alias]], [Sample.outside: [f.key]],
                [Sample.project: [f.key], Sample.outside: [f.key]],
                [Sample.project: [f.key], Sample.unknown: [f.key]]
            ]
            for links in rejected {
                let page = try f.index(links)
                #expect(page.rows.isEmpty && page.excluded.contains(f.key))
            }
            #expect(try f.index(shared, customer: single).rows.isEmpty)
            #expect(try f.index(shared, work: hidden).rows.isEmpty)
            #expect(throws: Problem.self) { try f.index(customer: .init(folderID: Sample.unknown)) }
            #expect(throws: Problem.self) { try f.index([Sample.project: [f.key, f.key]]) }
        }
    }

    @Test func localPrimaryAndSupplementalReferencesRespectOriginAndCustomer() throws {
        try isolated { (f: Fixture) throws -> Void in
            let remoteOnly = OmniCustomerScope(folderID: Sample.folder, sources: .omni)
            let primary = Sample.task(in: Sample.project, key: f.key)
            var extra = Sample.task(in: Sample.project), outside = Sample.task(in: Sample.outside)
            extra.materials = [TaskMaterial(key: f.key, anchor: nil)]
            outside.materials = extra.materials
            for item in [primary, extra] {
                #expect(try f.index([:], items: [item]).rows.map(\.id) == [f.key])
                #expect(try f.index([:], customer: remoteOnly, items: [item]).rows.isEmpty)
                #expect(try f.index(items: [item, outside]).rows.isEmpty)
            }
        }
    }

    @Test func droppedProjectVetoesDirectTaskAndSharedNotesButDoneKeepsHistory() throws {
        try isolated { (f: Fixture) throws -> Void in
            func catalog(_ status: OmniCatalog.ProjectStatus) -> OmniCatalog {
                let projects = Sample.catalog.projects.map { project in
                    var value = project
                    if value.id == Sample.project { value.status = status }
                    return value
                }
                return OmniCatalog(folders: Sample.catalog.folders, projects: projects, taskIDs: [], parents: [:])
            }
            let dropped = catalog(.dropped), done = catalog(.done)
            let task = Sample.task(in: Sample.project, key: f.key)
            let shared = [Sample.project: [f.key], Sample.nested: [f.key]]
            #expect(try f.index(catalog: dropped).rows.isEmpty)
            #expect(try f.index([:], catalog: dropped, items: [task]).rows.isEmpty)
            #expect(try f.index(shared, catalog: dropped).rows.isEmpty)
            #expect(try f.index([Sample.nested: [f.key]], catalog: dropped, items: [task]).rows.isEmpty)
            #expect(try f.index(catalog: done).rows.map(\.id) == [f.key])
            #expect(try f.index([Sample.nested: [f.key]], catalog: dropped).rows.map(\.id) == [f.key])
        }
    }

    @Test func bindingRequiresTheVerifiedInstanceAndAnExactSourceEdition() throws {
        try isolated { (f: Fixture) throws -> Void in
            let item = Sample.task(in: Sample.project, key: f.key)
            let anchor = try #require(MeetingActionLocator.parse(f.document.body).first).anchor
            let reservation = MeetingActionBinding(occurrence: f.note.occurrence, key: f.key, anchor: anchor,
                task: .local(id: item.id), projectID: Sample.project, folderPath: [Sample.folder],
                customerID: Sample.folder)
            let pending = try MeetingActionLedger(home: f.home).insert(reservation)
            #expect(try f.index(items: [item]).rows.isEmpty)
            var bound = reservation
            bound.state = .bound
            bound.reviewIdentity = item.reviewIdentity
            _ = try pending.update(bound, replacing: reservation)
            #expect(try f.index(items: [item]).rows.map(\.id) == [f.key])
            let replacement = Sample.task(in: Sample.project, key: f.key)
            #expect(try f.index(items: [replacement]).rows.isEmpty)
            var edit = f.document
            edit.body += Sample.lineBreak
            let current = try LibraryStore.save(edit, in: f.shelf.library)
            let shelf = Shelf(library: current, mode: f.shelf.mode)
            #expect(try f.index(items: [item], shelves: [shelf]).rows.isEmpty)
        }
    }

    @Test func remoteReceiptNeedsACurrentSnapshotEvenForManuallyLinkedNotes() throws {
        try isolated { (f: Fixture) throws -> Void in
            var task = Sample.task(in: Sample.project, key: f.key)
            task.origin = .omniFocus
            task.remoteID = Sample.remote
            let state = OmniCatalog.CompletionState(repeating: false, past: false, modified: nil)
            let catalog = OmniCatalog(folders: Sample.catalog.folders, projects: Sample.catalog.projects,
                                      taskIDs: [Sample.remote], parents: [:], tags: [], plannedDates: [:],
                                      displayOnly: [], completionStates: [Sample.remote: state])
            let pending = TaskLink(id: UUID(), key: f.key, anchor: nil, title: task.title, created: ActionFixture.now,
                                   remoteID: nil, status: nil, checked: nil)
            var receipt = pending
            receipt.remoteID = Sample.remote
            receipt.checked = MeetingFixture.start
            receipt.status = .open
            var missing = receipt
            missing.status = .missing
            let invalid: [[TaskLink]] = [[], [pending], [missing]]
            for links in invalid {
                #expect(try f.index(catalog: catalog, items: [task], links: links).rows.isEmpty)
            }
            let stale: [Date?] = [nil, ActionFixture.now]
            for sync in stale {
                #expect(try f.index(catalog: catalog, items: [task], links: [receipt], lastSync: sync).rows.isEmpty)
            }
            let page = try f.index([:], catalog: catalog, items: [task], links: [receipt])
            #expect(page.rows.map(\.id) == [f.key])
            let anchor = try #require(MeetingActionLocator.parse(f.document.body).first).anchor
            let binding = MeetingActionBinding(occurrence: f.note.occurrence, key: f.key, anchor: anchor,
                task: .remote(linkID: receipt.id, remoteID: Sample.remote), projectID: Sample.project,
                folderPath: [Sample.folder], reviewIdentity: task.reviewIdentity, customerID: Sample.folder, state: .bound)
            _ = try MeetingActionLedger(home: f.home).insert(binding)
            let bound = try f.index([:], catalog: catalog, items: [task], links: [receipt])
            #expect(bound.rows.map(\.id) == [f.key])
            task.reviewID = UUID()
            #expect(try f.index(catalog: catalog, items: [task], links: [receipt]).rows.isEmpty)
        }
    }

    @Test func unmountedBlockedOrChangedDocumentsCannotSupplyDecisions() throws {
        try isolated { (f: Fixture) throws -> Void in
            #expect(try f.index(shelves: []).rows.isEmpty)
            #expect(try f.index(blocked: [f.shelf.id]).rows.isEmpty)
            #expect(throws: Problem.self) { try f.index(shelves: [f.shelf, f.shelf]) }
            var edit = f.document
            edit.body = edit.body.precomposedStringWithCanonicalMapping
            try #require(!edit.body.utf8.elementsEqual(f.document.body.utf8))
            let updated = try LibraryStore.save(edit, in: f.shelf.library)
            #expect(try f.index().rows.isEmpty)
            let refreshed = try f.index(shelves: [Shelf(library: updated, mode: f.shelf.mode)])
            let decision = try #require(refreshed.rows.first?.decisions.first)
            #expect(decision.text.utf8.elementsEqual(Sample.decision.precomposedStringWithCanonicalMapping.utf8))
        }
    }

    @Test func budgetCountsUTF8TitleBodyAndEveryAttachmentField() throws {
        try isolated { (f: Fixture) throws -> Void in
            let plain = Entry(library: f.shelf.library, mode: f.shelf.mode, doc: f.document)
            let bytes = f.document.title.utf8.count + f.document.body.utf8.count
            var remaining = bytes
            try Budget.reserve(plain, remaining: &remaining)
            #expect(remaining == .zero)
            #expect(throws: Problem.self) { try Budget.reserve(plain, remaining: &remaining) }
            var doc = f.document
            doc.sources = [Sample.file]
            let attached = Entry(library: f.shelf.library, mode: f.shelf.mode, doc: doc)
            remaining = bytes
            #expect(throws: Problem.self) { try Budget.reserve(attached, remaining: &remaining) }
            let fields = [Sample.file.name, Sample.file.digest, Sample.segment.locator, Sample.segment.text]
            remaining = fields.reduce(bytes) { $0 + $1.utf8.count }
            try Budget.reserve(attached, remaining: &remaining)
            #expect(remaining == .zero)
        }
    }

    @Test func rejectedNotesAreExcludedBeforeChargingTheirAttachmentBudget() throws {
        try isolated { (f: Fixture) throws -> Void in
            let library = f.shelf.library
            var oversized = f.document
            oversized.sources = Array(repeating: Sample.file, count: Policy.maxFiles + 1)
            let input = Library(id: library.id, name: library.name, revision: library.revision,
                                root: library.root, documents: [oversized])
            let shelf = Shelf(library: input, mode: f.shelf.mode)
            #expect(throws: Problem.self) { try f.index(shelves: [shelf]) }
            for other in [Sample.unknown, Sample.outside] {
                let mixed = [Sample.project: [f.key], other: [f.key]]
                #expect(try f.index(mixed, shelves: [shelf]).rows.isEmpty)
            }
            #expect(try f.index(shelves: [shelf], omitting: f.note.occurrence).rows.isEmpty)
            #expect(try f.index(shelves: [shelf], blocked: [shelf.id]).rows.isEmpty)
            #expect(try f.index(shelves: [Shelf(library: input, mode: .example)]).rows.isEmpty)
        }
    }

    @Test func ordinaryMaterialUsesTheRemainingNoteBudget() throws {
        try isolated { (f: Fixture) throws -> Void in
            let copy = Document(title: f.document.title, body: f.document.body)
            let library = try LibraryStore.save(copy, in: f.shelf.library)
            let shelf = Shelf(library: library, mode: f.shelf.mode)
            let note = try f.index(shelves: [shelf])
            let stored = try #require(library.documents.first { $0.id == copy.id })
            let entry = Entry(library: library, mode: shelf.mode, doc: stored)
            let material = [entry.id: CitationDocument(entry: entry)]
            let bytes = stored.title.utf8.count + stored.body.utf8.count
            #expect(note.remainingBytes == Budget.batch - bytes)
            #expect(try Index(home: f.home).remainingBytes == Budget.batch)
            let combined = bytes + bytes
            let used = Budget.batch - note.remainingBytes
            try BriefingEvidence.verifyMaterials(material, budget: combined - used)
            #expect(throws: Problem.self) {
                try BriefingEvidence.verifyMaterials(material, budget: combined - used - Sample.byte)
            }
            var all = material
            all[f.key] = try #require(note.rows.first?.citation)
            try BriefingEvidence.verifyMaterials(all, budget: combined)
            #expect(throws: Problem.self) {
                try BriefingEvidence.verifyMaterials(all, budget: combined - Sample.byte)
            }
        }
    }

    @Test func draftAndLedgerOnlyKeysStayExcludedAndInvalidateEarlierSnapshots() throws {
        try isolated(saved: false) { f in
            let draft = try f.index()
            #expect(draft.rows.isEmpty && draft.excluded == [f.key])
            var note = f.note
            note.draft = nil
            _ = try MeetingBook(home: f.home).publish(note)
            #expect(throws: Problem.self) { try draft.check() }
            let offline = try Index(home: f.home)
            #expect(offline.rows.isEmpty && offline.excluded == [f.key])
            let anchor = try #require(MeetingActionLocator.parse(Sample.body).first).anchor
            let other = EntryKey(library: f.shelf.id, document: UUID())
            let slot = try MeetingFixture.row(MeetingFixture.start)
            let pending = MeetingActionBinding(occurrence: slot.id, key: other, anchor: anchor, task: .local(id: UUID()))
            _ = try MeetingActionLedger(home: f.home).insert(pending)
            #expect(throws: Problem.self) { try offline.check() }
            let latest = try Index(home: f.home)
            #expect(latest.rows.isEmpty && latest.excluded == [f.key, other])
            try latest.check()
        }
    }

    @Test func tableCommentDoesNotExposeHiddenDecisions() throws {
        let lines = [Note.result, "| 表格 |", "| --- |", "| <!-- |", "", Sample.second, "-->", Sample.decision]
        let rows = try Extractor.decisions(in: lines.joined(separator: Sample.lineBreak))
        #expect(rows.map(\.text) == [Sample.decision])
    }

    @Test func fullLengthTablesNeverBecomeDecisions() throws {
        for count in Sample.gridBoundary {
            let table = Sample.tableHeader + Array(repeating: Sample.cell, count: count)
            let lines = [Note.result] + table + ["", Sample.decision]
            let rows = try Extractor.decisions(in: lines.joined(separator: Sample.lineBreak))
            #expect(rows == [MeetingBriefDecision(line: lines.count, text: Sample.decision)])
        }
    }

    @Test func hiddenHeadingsAndInlineCodeCannotEndTheDecisionSection() throws {
        for example in [Sample.hiddenHeading, [Sample.codeHeading], [Sample.inlineExample]] {
            let accepted = [Note.result] + example + [Sample.decision]
            let lines = accepted + [Sample.visibleHeading, Sample.second]
            let rows = try Extractor.decisions(in: lines.joined(separator: Sample.lineBreak))
            #expect(rows == [MeetingBriefDecision(line: accepted.count, text: Sample.decision)])
        }
    }

    @Test func struckDecisionsAreExcludedAndEscapedDelimitersRemainLiteral() throws {
        let lines = [Note.result] + Sample.suppressed + [Sample.literalStrike]
        let rows = try Extractor.decisions(in: lines.joined(separator: Sample.lineBreak))
        #expect(rows == [MeetingBriefDecision(line: lines.count, text: Sample.literalStrike)])
    }

    @Test func onlyDecisionProseRetainsPhysicalLineNumbers() throws {
        let lines = [Note.discussion, "~~~md", Note.result, Sample.second, "~~~", Sample.second,
                     Note.result, Sample.decision, "", "    缩进代码", "\t示例", "`行内示例`", "> 引用",
                     "| 表格 |", "| --- |", "| 示例 |", "<!--", Sample.second, "-->", "暂无结论。", "- TBD",
                     " ````md", Note.actions, "```", Sample.second, "````", "- " + Sample.decision,
                     "1. " + Sample.second, "- [ ] 任务", "### 其他分区", Sample.second, Note.materials, Sample.second]
        let rows = try Extractor.decisions(in: lines.joined(separator: Sample.lineBreak))
        #expect(rows.map(\.text) == [Sample.decision, Sample.decision, Sample.second])
        let sources = [Sample.decision, "- " + Sample.decision, "1. " + Sample.second]
        let positions = try sources.map { line in try #require(lines.firstIndex(of: line)) + Sample.firstLine }
        #expect(rows.map(\.line) == positions)
        for prefix in [Note.topics, " " + Note.result, Note.result + "示例", Note.result + "\n~~~"] {
            #expect(try Extractor.decisions(in: prefix + Sample.lineBreak + Sample.second).isEmpty)
        }
    }

    @Test func invalidAndOversizedBodiesNeverYieldPartialDecisions() throws {
        let line = String(repeating: "样", count: MeetingPolicy.fieldLimit)
        let longest = Note.result + Sample.lineBreak + line
        #expect(try Extractor.decisions(in: longest).map(\.text) == [line])
        let rows = Array(repeating: Sample.decision, count: MeetingActionPolicy.limit)
        let full = ([Note.result] + rows).joined(separator: Sample.lineBreak)
        #expect(try Extractor.decisions(in: full).count == rows.count)
        for invalid in [longest + "字", full + Sample.lineBreak + Sample.second, full + "\0"] {
            #expect(throws: Problem.self) { try Extractor.decisions(in: invalid) }
        }
    }
}
