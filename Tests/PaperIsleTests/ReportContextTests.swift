import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("报告范围与跨重启版本")
struct ReportContextTests {
    @Test func scope() throws {
        let today = PlanPolicy.calendar.startOfDay(for: .now)
        var context = ReportContext(kind: .day, date: today, filter: .init())
        try context.validate()
        let data = try JSONEncoder().encode(context)
        #expect(try JSONDecoder().decode(ReportContext.self, from: data) == context)
        context = ReportContext(kind: .day, date: today, filter: .init(sources: .all))
        #expect(throws: Problem.self) { try context.validate() }
        context = ReportContext(kind: .day, date: today, filter: .init(folderID: "folder", sources: .all))
        try context.validate()
        context.folders = []
        #expect(throws: Problem.self) { try context.validate() }
        context.folders = nil
        context.zone = "invalidZone"
        #expect(throws: Problem.self) { try context.validate() }
    }

    @MainActor @Test func reopenWithCustomerAndRevoke() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date.now
        let today = PlanPolicy.calendar.startOfDay(for: now)
        let store = PlanStore(home: home)
        let project = PlanFacet(id: "first", path: ["模拟", "样例"])
        let record = OmniPlanRecord(id: "one", title: "核对", project: project, tags: [], planned: today,
                                    due: nil, completed: now, status: .completed)
        let catalog = OmniCatalog(folders: [.init(id: "folder", name: "模拟", parentID: nil)],
                                  projects: [.init(id: project.id, name: project.name, folderID: "folder")],
                                  taskIDs: [record.id], parents: [:])
        try store.mergeSnapshot(OmniSnapshot(items: [record], catalog: catalog), links: [], at: now)
        let plan = home.appendingPathComponent(PlanArchivePolicy.file)
        let before = try Data(contentsOf: plan)
        let doc = Document(title: "内部资料", body: "原文")
        let library = Library(id: UUID(), name: "测试", revision: UUID(), root: home, documents: [doc])
        let shelf = Shelf(library: library, mode: .readOnly)
        let source = ReportSourceStamp.capture(store: store, shelves: [shelf])
        let filter = OmniTodayIndex.Filter(project: .project(project.id), folderID: "folder", sources: .all)
        let day = ReportContext(kind: .day, date: today, filter: filter)
        var daily = WorkDayDraft(date: today, summary: "工具处理后的内容", derivedSummary: true)
        daily.options.includeLinks = true
        daily.options.upcomingNote = "手写补充"
        let initial = ReportEntry(context: day, source: source, content: .daily(daily), composition: "已确认写作稿")
        let archive = ReportArchive(home: home)
        let book = try archive.save(initial, id: UUID(), expected: nil, checkpoint: false)
        let reboot = PlanStore(home: home)
        let reopened = try ReportArchive(home: home).read(book.id).current
        try reopened.source.check(store: reboot, shelves: [shelf])
        #expect(reopened.manual == daily.options.upcomingNote)
        #expect(reopened.composition == initial.composition)
        let input = try WorkDayInput(store: reboot, filter: reopened.context.filter, shelves: [shelf], now: now)
        let page = try input.load(date: reopened.context.date)
        #expect(page.day.completed.count == 1)
        try input.verifyOutput(store: reboot, page: page, draft: daily, current: [shelf])
        #expect(throws: Problem.self) { try reopened.source.check(store: reboot, shelves: []) }
        let start = try WorkWeekInput.monday(containing: today, through: now)
        let merged = ReportContext(kind: .week, date: start, filter: .init(sources: .all), folders: ["folder"])
        var weekly = WorkWeekDraft(start: start, reportFolders: merged.folders, highlights: [])
        weekly.summary = "周总结"
        let entry = ReportEntry(context: merged, source: source.usingLinks(false), content: .weekly(weekly))
        let journal = try archive.save(entry, id: UUID(), expected: nil, checkpoint: false)
        let saved = try archive.read(journal.id).current
        #expect(saved.content == entry.content && saved.context == merged)
        let week = try WorkWeekInput(store: reboot, filter: saved.context.filter, now: now,
                                     reportFolders: saved.context.folders)
        #expect(try week.load(start: start, filter: saved.context.filter,
                              reportFolders: saved.context.folders).completed.count == 1)
        let context = ReportContext(kind: .project, date: today, filter: filter)
        let delivery = try DeliveryInput(store: reboot, shelves: [shelf], context: context, now: now)
        let result = try delivery.load()
        var selection = DeliveryDraft()
        selection.selection.records = Set(result.records.map(\.id))
        let projectEntry = ReportEntry(context: context, source: delivery.source, content: .delivery(selection))
        let third = try archive.save(projectEntry, id: UUID(), expected: nil, checkpoint: false)
        #expect(try archive.read(third.id).current.content == projectEntry.content)
        #expect(try Data(contentsOf: plan) == before)
        try reboot.save(PlanItem(title: "更新计划"), replacing: nil)
        #expect(throws: Problem.self) { try saved.source.check(store: reboot, shelves: [shelf]) }
    }

    @MainActor @Test func mountScopeAndHandoff() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let library = Library(id: UUID(), name: "资料", revision: UUID(), root: home, documents: [])
        let shelf = Shelf(library: library, mode: .readOnly)
        let empty = ReportSourceStamp.capture(store: store, shelves: [])
        #expect(throws: Problem.self) { try empty.check(store: store, shelves: [shelf]) }
        let related = empty.restricted(to: [shelf.id])
        #expect(throws: Problem.self) { try related.check(store: store, shelves: [shelf]) }
        try empty.restricted(to: []).check(store: store, shelves: [shelf])
        let linked = ReportSourceStamp.capture(store: store, shelves: [shelf]).restricted(to: [shelf.id])
        #expect(throws: Problem.self) { try linked.check(store: store, shelves: [shelf, shelf]) }
        #expect(throws: Problem.self) { try linked.check(store: store, shelves: []) }
        let note = Document(title: "核对", body: "说明")
        let plain = ReportTransfer(document: note, source: linked.usingLinks(false), requiresOmni: false)
        let work = ReportTransfer(document: note, source: linked, requiresOmni: true)
        #expect(throws: Problem.self) { try work.check(store: store, shelves: [shelf], enabled: true, needsRefresh: true) }
        #expect(throws: Problem.self) { try work.check(store: store, shelves: [shelf], enabled: false, needsRefresh: false) }
        try Data([1]).write(to: home.appendingPathComponent(TaskLinkArchivePolicy.file))
        try plain.check(store: store, shelves: [], enabled: false, needsRefresh: true)
        #expect(throws: Problem.self) { try work.check(store: store, shelves: [shelf], enabled: true, needsRefresh: false) }
    }

    @MainActor @Test func stablePlan() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let stamp = ReportSourceStamp(plan: store.reportDigest)
        try stamp.check(store: PlanStore(home: home), shelves: [])
        try Data([1]).write(to: home.appendingPathComponent(PlanArchivePolicy.file))
        #expect(throws: Problem.self) { try stamp.check(store: store, shelves: []) }
    }
}
