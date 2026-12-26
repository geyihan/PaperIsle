import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ProjectDeliveryTests {
    private let date = PlanPolicy.calendar.startOfDay(for: .now)
    private let project = PlanFacet(id: "p", path: ["组", "交付"])
    private var context: ReportContext {
        .init(kind: .project, date: date, filter: .init(project: .project(project.id)))
    }

    private func task(_ id: String) -> PlanItem {
        PlanItem(title: "核对", origin: .omniFocus, project: project, remoteID: id)
    }

    private func catalog(_ tasks: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
        OmniCatalog(folders: [.init(id: "f", name: "组", parentID: nil)],
                    projects: [.init(id: project.id, name: "交付", folderID: "f"),
                               .init(id: "other", name: "交付", folderID: "f")],
                    taskIDs: tasks.filter { !$0.missing }.compactMap(\.remoteID), parents: parents)
    }

    @Test func hierarchyAndMaterials() throws {
        var parent = task("group")
        parent.actualMinutes = 120
        var child = task("child")
        child.status = .done
        child.planned = date.addingTimeInterval(-86400)
        child.completed = date
        child.actualMinutes = 60
        child.estimatedMinutes = 50
        child.milestone = true
        let key = EntryKey(library: UUID(), document: UUID())
        child.key = key
        var sibling = task("sibling")
        sibling.due = child.planned
        sibling.key = key
        sibling.extra = true
        var missing = task("missing")
        missing.missing = true
        var cancelled = task("cancelled")
        cancelled.status = .cancelled
        var other = task("otherTask")
        other.project = .init(id: "other", path: project.path)
        let tasks = [parent, child, sibling, missing, cancelled, other]
        let directory = catalog(tasks, parents: ["child": "group"])
        let result = try ProjectDelivery(context: context, catalog: directory, items: tasks, documents: [key], now: date)
        #expect(result.records.map(\.id) == [child.id, sibling.id])
        #expect(result.parents == 1 && result.cancelled == 1 && result.missing == 1)
        #expect(result.totals.count == 2 && result.totals.completed == 1 && result.totals.overdue == 1)
        #expect(result.totals.milestones == 1 && result.totals.estimatedMinutes == 50)
        #expect(result.totals.actualMinutes == 60 && result.totals.actualCount == 1)
        #expect(result.records.first?.planned != result.records.first?.completed)
        #expect(result.materials.count == 1 && result.materials.first?.linkedTasks == 2)
        #expect(result.materials.first?.title == nil)
        #expect(result.materials.first?.firstTask == child.title)
        #expect(throws: (any Error).self) {
            try ProjectDelivery(context: context, catalog: directory, items: tasks,
                                work: .init(excludedProjects: [project.id]), now: date)
        }
    }

    @Test func occurrencesAndUnknownDates() throws {
        var first = task("first")
        first.status = .done
        var second = task("second")
        second.reviewID = UUID()
        second.status = .done
        second.completed = date.addingTimeInterval(3600)
        let result = try DeliveryTotals(items: [first, second, first], now: date)
        #expect(result.count == 2 && result.undated == 2 && result.completed == 0 && result.actualCount == 0)
        second.reviewID = first.reviewIdentity
        #expect(throws: (any Error).self) { try DeliveryTotals(items: [first, second], now: date) }
    }

    @Test func deliveryOutputBoundaries() throws {
        let doc = Document(title: "验收手册", body: "内部原文")
        let library = Library(id: UUID(), name: "内部库", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc])
        let key = EntryKey(library: library.id, document: doc.id)
        var record = task("privateRemote")
        record.actualMinutes = 75
        record.note = "内部备注"
        record.title = "可公开的结果"
        record.status = .done
        record.completed = date
        var excluded = task("excluded")
        excluded.title = "不公开"
        let tasks = [record, excluded]
        let page = try ProjectDelivery(context: context, catalog: catalog(tasks), items: tasks, documents: [key],
                                       shelves: [Shelf(library: library, mode: .readOnly)], now: date)
        var draft = DeliveryDraft()
        #expect(throws: Problem.self) { try page.report(draft, asOf: date) }
        draft.selection.records.insert(record.reviewIdentity)
        draft.selection.materials.insert(key)
        draft.selection.summary = "验收通过"
        let external = try page.report(draft, asOf: date)
        #expect(page.materials.first?.library == library.name)
        #expect(external.markdown.contains(doc.title) && external.markdown.contains(record.title))
        for hidden in [record.note, "privateRemote", doc.body, excluded.title, key.link, "75 分钟", library.name] {
            #expect(!external.markdown.contains(hidden))
        }
        draft.audience = .team
        #expect(draft.selection.records.isEmpty && draft.selection.summary.isEmpty)
        draft.selection.summary = "内部说明"
        draft.selection.materials.insert(key)
        let team = try page.report(draft, asOf: date)
        #expect(team.markdown.contains(key.link) && team.markdown.contains("75 分钟"))
        #expect(try team.draft().body == team.body)
        draft.audience = .external
        #expect(try page.report(draft, asOf: date).markdown == external.markdown)
        let missing = try ProjectDelivery(context: context, catalog: catalog(tasks), items: tasks, documents: [key], now: date)
        #expect(throws: Problem.self) { try missing.report(draft, asOf: date) }
        draft.selection.records.insert(UUID())
        #expect(throws: Problem.self) { try page.report(draft, asOf: date) }
        draft.selection.summary = String(repeating: "字", count: PlanPolicy.maxNote + 1)
        #expect(throws: Problem.self) { try draft.selection.validate() }
    }

    @Test func hiddenAudienceCannotBlockSavingAfterEdits() throws {
        let rows = [task("active")]
        let result = try ProjectDelivery(context: context, catalog: catalog(rows), items: rows, now: date)
        var draft = DeliveryDraft()
        draft.external.summary = String(repeating: "字", count: PlanPolicy.maxNote)
        try draft.validate()
        draft.team.summary = "内部说明"
        draft.audience = .team
        draft.external.summary += "字"
        #expect(throws: Problem.self) { try draft.validate() }
        #expect(throws: Problem.self) { try result.report(draft, asOf: date) }
        draft.external.summary = "有效"
        draft.team.summary = "内部\u{0}说明"
        draft.audience = .external
        #expect(throws: Problem.self) { try draft.validate() }
    }

    @Test func customerScope() throws {
        let local = PlanItem(title: "本地", project: project)
        let rows = [task("active"), local]
        let directory = catalog(rows)
        #expect(try ProjectDelivery(context: context, catalog: directory, items: rows, now: date).totals.count == 1)
        let mixed = ReportContext(kind: .project, date: date,
                                  filter: .init(project: .project(project.id), folderID: "f", sources: .all))
        #expect(try ProjectDelivery(context: mixed, catalog: directory, items: rows, now: date).totals.count == 2)
        let invalid = ReportContext(kind: .project, date: date,
                                    filter: .init(project: .project(project.id), sources: .all))
        #expect(throws: (any Error).self) { try invalid.validate() }
    }
}
