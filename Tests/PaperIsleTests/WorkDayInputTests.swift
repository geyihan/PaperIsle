import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("今日工作记录和计划中心联动")
struct WorkDayInputTests {
    private enum Sample {
        static let cross = "跨日完成", inbox = "未排期完成", early = "提前完成", current = "当日完成"
        static let id = "current", document = "校对手册", section = "原文中不可导出的段落"
        static let note = "本机工作记录", summary = "完成交接并保留结果", extra = "下次需要核对的项目"
        static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        static let today = PlanPolicy.calendar.startOfDay(for: now)
        static let before = today.addingTimeInterval(-1)
        static let filter = PlanFilter(scope: .day, focus: today, source: .omniFocus)
        static let tasks = [
            task("cross", cross, planned: before, completed: today),
            task("inbox", inbox, planned: nil, completed: now),
            task("early", early, planned: today, completed: before),
            task(id, current, planned: today, completed: now)
        ]

        private static func task(_ id: String, _ title: String, planned: Date?, completed: Date) -> OmniPlanRecord {
            OmniPlanRecord(id: id, title: title, project: nil, tags: [], planned: planned,
                           due: nil, completed: completed, status: .completed)
        }
    }

    private typealias S = Sample

    private func fixture(_ body: (PlanStore, URL, Shelf) throws -> Void) throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let store = PlanStore(home: root)
        let snapshot = OmniSnapshot(items: S.tasks, catalog: .init(folders: [], projects: [],
            taskIDs: S.tasks.map(\.id), parents: [:]))
        try store.mergeSnapshot(snapshot, links: [], at: S.now)
        let doc = Document(title: S.document, body: S.section)
        let library = Library(id: UUID(), name: S.document, revision: UUID(), root: root, documents: [doc])
        let shelf = Shelf(library: library, mode: .readOnly)
        let task = try #require(store.items.first { $0.remoteID == S.id })
        var edited = task
        edited.note = S.note
        try store.save(edited, replacing: task)
        let item = try #require(store.items.first { $0.remoteID == S.id })
        _ = try store.attachDocument(item, to: Entry(library: library, mode: shelf.mode, doc: doc), version: store.generation)
        try body(store, root, shelf)
    }

    @Test("客户报告只允许输出明确核对过的这份混合预览")
    func consentExpiresOnPreviewChange() {
        let current = UUID(), changed = UUID()
        var consent = CustomerReportConsent()
        #expect(!consent.allows(.all, preview: current))
        #expect(consent.allows(.omni, preview: current) && consent.allows(nil, preview: current))
        consent.set(true, for: current)
        #expect(consent.allows(.all, preview: current))
        #expect(!consent.allows(.all, preview: changed) && !consent.allows(.all, preview: nil))
        consent.set(false, for: current)
        #expect(!consent.allows(.all, preview: current))
        consent.set(true, for: nil)
        #expect(!consent.allows(.all, preview: current))
    }

    @Test("相同客户、日期和计划版本不能交换不同来源的日报")
    func outputChecksExactSourceSelection() throws {
        try fixture { store, _, shelf in
            let folder = OmniCatalog.Folder(id: "club", name: "阅读", parentID: nil)
            let project = OmniCatalog.Project(id: "proof", name: "校对", folderID: folder.id)
            let catalog = OmniCatalog(folders: [folder], projects: [project], taskIDs: [], parents: [:])
            try store.mergeSnapshot(.init(items: [], catalog: catalog), links: [], at: S.now)
            try store.save(PlanItem(title: S.extra, status: .done, completed: S.now,
                                    project: .init(id: project.id, path: [project.name])), replacing: nil)
            let standard = try WorkDayInput(store: store, filter: .init(folderID: folder.id), shelves: [shelf], now: S.now)
            let mixed = try WorkDayInput(store: store, filter: .init(folderID: folder.id, sources: .all),
                                         shelves: [shelf], now: S.now)
            let page = try mixed.load(date: S.now)
            let draft = WorkDayDraft(date: S.today)
            #expect(try standard.load(date: S.now).day.completed.isEmpty)
            #expect(try page.report(for: draft).body.contains(S.extra))
            try mixed.verifyOutput(store: store, page: page, draft: draft, current: [shelf])
            #expect(throws: Problem.self) {
                try standard.verifyOutput(store: store, page: page, draft: draft, current: [shelf])
            }
            #expect(throws: Problem.self) {
                try WorkDayInput(store: store, filter: .init(sources: .all), shelves: [shelf], now: S.now)
            }
        }
    }

    @Test func calendarKeepsTwoScheduledTasksAndWorkDayCountsThreeActualCompletions() throws {
        try fixture { store, _, shelf in
            let input = try WorkDayInput(store: store, filter: .init(), shelves: [shelf], now: S.now)
            let work = try input.load(date: S.now)
            #expect(Set(work.day.completed.map(\.title)) == [S.inbox, S.cross, S.current])
            let previous = try input.load(date: S.before)
            #expect(previous.day.completed.map(\.title) == [S.early])
            let calendar = try PlanProjection.make(items: store.items, preferences: .init(), filter: S.filter)
            #expect(Set(calendar.rows.map(\.title)) == [S.current, S.early])
            let planned = try PlanReport.make(page: calendar, filter: S.filter, group: .tag)
            #expect(planned.body.contains(S.early) && !planned.body.contains(S.cross))
            #expect(calendar.stats.finished == 2 && calendar.stats.total == 2)
            #expect(throws: Problem.self) { try previous.report(for: WorkDayDraft(date: S.today)) }
            #expect(throws: Problem.self) { try previous.writingMaterial(for: WorkDayDraft(date: S.today)) }
            #expect(store.lastSync == input.synced && store.generation == input.version)
        }
    }

    @Test func privateSwitchesProduceFreshPreviewAndNoChangesToLocalArchives() throws {
        try fixture { store, root, shelf in
            let files = [PlanArchivePolicy.file, TaskLinkArchivePolicy.file].map { root.appending(path: $0) }
            let before = try files.map { try Data(contentsOf: $0) }
            let input = try WorkDayInput(store: store, filter: .init(), shelves: [shelf], now: S.now)
            let page = try input.load(date: S.today)
            let key = try #require(page.documents.keys.first)
            var draft = WorkDayDraft(date: S.today)
            draft.summary = S.summary
            let basic = try page.report(for: draft)
            let material = try page.writingMaterial(for: draft)
            draft.options.includeNotes = true
            draft.options.includeLinks = true
            let detailed = try page.report(for: draft)
            #expect(try page.writingMaterial(for: draft) == material)
            #expect(material.contains(S.summary) && material.contains(S.current))
            for hidden in [key.link, S.document, S.note, S.section, S.early] { #expect(!material.contains(hidden)) }
            let note = try detailed.draft()
            #expect(note.body == detailed.body && note.body.contains(key.link) && note.body.contains(S.note))
            #expect(note.body.contains(S.summary) && !note.body.contains(S.section))
            let writing = try WorkDayWriting(mode: .details, draft: draft, page: page, preview: UUID(), consent: .init())
            #expect(writing.text.contains(S.current))
            for hidden in [key.link, S.document, S.note, S.section, S.summary] {
                #expect(!writing.text.contains(hidden))
            }
            draft.options.includeNotes = false
            draft.options.includeLinks = false
            let again = try page.report(for: draft)
            #expect(again.markdown == basic.markdown)
            #expect(!again.body.contains(key.link) && !again.body.contains(S.document) && !again.body.contains(S.note))
            #expect(try files.map { try Data(contentsOf: $0) } == before)
            try store.clearRemote()
            #expect(note.body == detailed.body && note.body.contains(S.current))
            #expect(throws: Problem.self) { try store.checkRevision(input.version) }
            #expect(throws: Problem.self) { try WorkDayInput(store: store, filter: .init(), shelves: []) }
        }
    }

    @Test func detachedAndIdenticallyNamedSourcesNeverContributeReplacementLinks() throws {
        try fixture { store, root, shelf in
            let original = shelf.library
            let twin = Shelf(library: Library(id: UUID(), name: original.name, revision: UUID(), root: root,
                                              documents: original.documents), mode: shelf.mode)
            let input = try WorkDayInput(store: store, filter: .init(), shelves: [twin], now: S.now)
            let page = try input.load(date: S.today)
            #expect(page.documents.isEmpty)
            var draft = WorkDayDraft(date: S.today)
            draft.options.includeLinks = true
            let report = try page.report(for: draft)
            #expect(report.body.contains(S.current) && !report.body.contains(S.document))
            try input.verifyLinks(store: store, day: page.day, current: [twin])
            #expect(throws: Problem.self) { try input.verifyLinks(store: store, day: page.day, current: [shelf]) }
            let loaded = try WorkDayInput(store: store, filter: .init(), shelves: [shelf], now: S.now)
            let changed = Shelf(library: Library(id: original.id, name: original.name, revision: UUID(),
                                                root: root, documents: []), mode: shelf.mode)
            #expect(throws: Problem.self) { try loaded.verifyLinks(store: store, day: page.day, current: [changed]) }
            #expect(throws: Problem.self) { try loaded.verifyLinks(store: store, day: page.day, current: []) }
        }
    }

    @Test func concurrentUnlinkAndChangedPlanInvalidateOnlyAffectedOutputs() throws {
        try fixture { store, root, shelf in
            let input = try WorkDayInput(store: store, filter: .init(), shelves: [shelf], now: S.now)
            let page = try input.load(date: S.today)
            var draft = WorkDayDraft(date: S.today)
            draft.options.includeLinks = true
            try input.verifyOutput(store: store, page: page, draft: draft, current: [shelf])
            let other = PlanStore(home: root)
            let remote = try #require(other.items.first(where: { $0.remoteID == S.id }))
            _ = try other.detachDocument(remote, version: other.generation)
            #expect(throws: Problem.self) {
                try input.verifyOutput(store: store, page: page, draft: draft, current: [shelf])
            }
            draft.options.includeLinks = false
            try input.verifyOutput(store: store, page: page, draft: draft, current: [shelf])
            try other.save(PlanItem(title: S.extra, planned: S.today), replacing: nil)
            #expect(throws: Problem.self) {
                try input.verifyOutput(store: store, page: page, draft: draft, current: [shelf])
            }
            #expect(throws: Problem.self) { try WorkDayInput(store: store, filter: .init(), shelves: [shelf]) }
        }
    }

    @Test func exportedMarkdownMatchesTheApprovedScopeAndCannotOverwriteASavedReport() throws {
        try fixture { store, root, shelf in
            let input = try WorkDayInput(store: store, filter: .init(query: S.current), shelves: [shelf], now: S.now)
            let page = try input.load(date: S.today)
            let wider = try WorkDayInput(store: store, filter: .init(), shelves: [shelf], now: S.now)
            var draft = WorkDayDraft(date: S.today)
            draft.summary = S.summary
            let report = try page.report(for: draft)
            #expect(throws: Problem.self) {
                try wider.verifyOutput(store: store, page: page, draft: draft, current: [shelf])
            }
            try input.verifyOutput(store: store, page: page, draft: draft, current: [shelf])
            let folder = root.deletingLastPathComponent().appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: MarkdownExport.filename(report.filename))
            try MarkdownExport.report.write(report.markdown, to: file, excluding: [root])
            draft.options.includeNotes = true
            let changed = try page.report(for: draft)
            #expect(throws: Problem.self) {
                try MarkdownExport.report.write(changed.markdown, to: file, excluding: [root])
            }
            let stored = try String(contentsOf: file, encoding: .utf8)
            #expect(stored == report.markdown && !stored.contains(S.note) && !stored.contains(S.inbox))
            #expect(stored.contains(S.current) && stored.contains(S.summary))
        }
    }

    @Test func sensitiveFieldsAndPrivateAdjustmentsAreBoundToOneDay() throws {
        var draft = WorkDayDraft(date: S.today)
        #expect(!draft.needsConfirmation(saved: nil))
        draft.options.groupByProject = false
        draft.options.includeLinks = true
        draft.options.includeNotes = true
        draft.options.includePending = true
        draft.options.includeUpcoming = true
        #expect(!draft.needsConfirmation(saved: nil))
        draft.summary = S.summary
        draft.options.upcomingNote = S.extra
        draft.options.excludedUpcoming.insert(UUID())
        #expect(draft.needsConfirmation(saved: nil))
        #expect(!draft.needsConfirmation(saved: draft.exportedEdits))
        draft.options.includeUpcoming = false
        #expect(draft.needsConfirmation(saved: draft.exportedEdits))
        let next = draft.moving(to: S.before)
        #expect(!next.needsConfirmation(saved: nil))
        #expect(!next.options.groupByProject && !next.options.includeLinks && !next.options.includeNotes)
        #expect(!next.options.includePending && !next.options.includeUpcoming && next.options.excludedUpcoming.isEmpty)
        #expect(next.date == PlanPolicy.calendar.startOfDay(for: S.before))
    }

    @Test func movingProjectToAnIdenticallyNamedBranchInvalidatesTheApprovedReport() throws {
        try fixture { store, _, shelf in
            let old = OmniCatalog.Folder(id: "old", name: "读书会", parentID: nil)
            let twin = OmniCatalog.Folder(id: "new", name: old.name, parentID: nil)
            let project = PlanFacet(id: "book", path: [old.name, "校对"])
            let record = OmniPlanRecord(id: S.id, title: S.current, project: project, tags: [], planned: S.today,
                                        due: nil, completed: S.now, status: .completed)
            func snapshot(in folder: OmniCatalog.Folder) -> OmniSnapshot {
                let membership = OmniCatalog.Project(id: project.id, name: project.name, folderID: folder.id)
                let catalog = OmniCatalog(folders: [old, twin], projects: [membership], taskIDs: [S.id], parents: [:])
                return OmniSnapshot(items: [record], catalog: catalog)
            }
            try store.mergeSnapshot(snapshot(in: old), links: [], at: S.now)
            let filter = OmniTodayIndex.Filter(project: .project(project.id), folderID: old.id)
            let original = try WorkDayInput(store: store, filter: filter, shelves: [shelf], now: S.now)
            let approved = try original.load(date: S.today)
            let draft = WorkDayDraft(date: S.today)
            #expect(try approved.report(for: draft).body.contains(S.current))
            try original.verifyOutput(store: store, page: approved, draft: draft, current: [shelf])
            try store.mergeSnapshot(snapshot(in: twin), links: [], at: S.now)
            #expect(throws: Problem.self) {
                try original.verifyOutput(store: store, page: approved, draft: draft, current: [shelf])
            }
            let fresh = try WorkDayInput(store: store, filter: filter, shelves: [shelf], now: S.now)
            #expect(throws: Problem.self) { try fresh.load(date: S.today) }
            #expect(throws: Problem.self) {
                try fresh.verifyOutput(store: store, page: approved, draft: draft, current: [shelf])
            }
        }
    }
}
