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

    @Test("两项各 35 秒在月报与内部交付中累计 1 分钟 10 秒，对外稿不含工时")
    func preciseEffortAcrossReports() throws {
        enum Sample {
            static let ids = ["first", "second"]
            static let seconds = 35
            static let duration = "1 分钟 10 秒", single = "35 秒"
        }
        var end = date
        var tasks = [PlanItem]()
        for id in Sample.ids {
            var item = task(id)
            item.status = .done
            item.completed = date
            let start = end.addingTimeInterval(-TimeInterval(Sample.seconds))
            try item.recordWork(.init(kind: .focus, spans: [.init(start: start, end: end)]))
            #expect(item.actualMinutes == nil)
            tasks.append(item)
            end = start
        }
        let directory = catalog(tasks)
        let index = try OmniTodayIndex(catalog: directory, items: tasks)
        let monthStart = try #require(PlanPolicy.calendar.dateInterval(of: .month, for: date)).start
        let scope = ReportContext(kind: .month, date: monthStart, filter: .init())
        let month = try PeriodPage(index: index, context: scope, now: date)
        let report = try month.report(draft: .init(), layout: nil)
        #expect(month.facts.recorded == tasks.count && month.facts.minutes == 1)
        #expect(report.body.contains(Sample.duration + "（2/2）"))
        let page = try ProjectDelivery(context: context, catalog: directory, items: tasks, now: date)
        #expect(page.totals.actualSeconds == Sample.seconds * tasks.count && page.totals.actualMinutes == 1)
        #expect(page.totals.actualCount == tasks.count)
        #expect(page.records.allSatisfy { $0.actualSeconds == Sample.seconds })
        var draft = DeliveryDraft()
        draft.external.records = Set(tasks.map(\.reviewIdentity))
        draft.team.records = draft.external.records
        let external = try page.report(draft, asOf: date)
        #expect(!external.body.contains(Sample.single) && !external.body.contains(Sample.duration))
        draft.audience = .team
        let team = try page.report(draft, asOf: date)
        #expect(team.body.contains(DeliveryUI.actual + Sample.duration + "（覆盖 2/2）"))
        #expect(team.body.contains(DeliveryUI.actual + Sample.single))
    }

    @Test func customerBranchesDoNotDoubleCountOrExposeExcludedDetails() throws {
        let cal = PlanPolicy.calendar
        let month = try #require(cal.date(from: DateComponents(year: 2024, month: 4, day: 1)))
        let now = try #require(cal.date(byAdding: .month, value: 1, to: month))
        let catalog = OmniCatalog(folders: [.init(id: "a", name: "同名", parentID: nil),
                                             .init(id: "b", name: "同名", parentID: nil),
                                             .init(id: "c", name: "子组", parentID: "a")],
                                  projects: ["a", "b", "c"].map { .init(id: "p" + $0, name: "交付", folderID: $0) },
                                  taskIDs: ["a", "b", "c"], parents: [:])
        let items = ["a", "b", "c"].map { key in
            var result = task(key)
            result.project = .init(id: "p" + key, path: key == "c" ? ["同名", "子组", "交付"] : ["同名", "交付"])
            result.status = .done
            result.title = "成果" + key
            result.completed = month
            return result
        }
        let scope = ReportContext(kind: .month, date: month, filter: .init(), folders: ["a", "b", "c"])
        let index = try OmniTodayIndex(catalog: catalog, items: items, workScope: .init(excludedProjects: ["pb"]))
        let page = try PeriodPage(index: index, context: scope, now: now)
        let counts = Dictionary(uniqueKeysWithValues: page.trends.map { ($0.id, $0.rows.last?.completed.count ?? -1) })
        #expect(counts == ["a": 1, "b": 0, "c": 1])
        #expect(Set(page.trends.map(\.label)).count == counts.count)
        let report = try page.report(draft: .init(includeTrend: true), layout: nil)
        #expect(!report.body.contains("成果b") && report.body.contains(PeriodUI.comparison))
        let plain = try page.report(draft: .init(), layout: nil)
        #expect(!plain.body.contains(PeriodUI.comparison))
        let revoked = try OmniTodayIndex(catalog: catalog, items: items, workScope: .init(excludedFolders: ["b"]))
        #expect(throws: (any Error).self) { try PeriodPage(index: revoked, context: scope, now: now) }
        let all = try PeriodPage(index: index, context: .init(kind: .month, date: month, filter: .init()), now: now)
        #expect(all.trends.isEmpty)
        #expect(throws: (any Error).self) { try all.report(draft: .init(includeTrend: true), layout: nil) }
    }

    @Test func reconcileMonthlyDeliveryAndQuarterlyPlan() throws {
        let cal = PlanPolicy.calendar
        func first(_ month: Int) throws -> Date {
            try #require(cal.date(from: DateComponents(year: 2024, month: month, day: 1)))
        }
        let jan = try first(1), feb = try first(2), apr = try first(4)
        var group = task("parent")
        group.title = "阶段"
        group.status = .done
        group.planned = jan
        group.completed = feb
        var child = task("child")
        child.title = "核对明细"
        child.status = .done
        child.completed = jan
        child.actualMinutes = 45
        var hidden = task("otherCustomer")
        hidden.title = "隐藏成果"
        hidden.project = PlanFacet(id: "other", path: project.path)
        hidden.status = .done
        hidden.completed = feb
        let items = [group, child, hidden]
        let index = try OmniTodayIndex(catalog: catalog(items, parents: ["child": "parent"]), items: items,
                                       workScope: .init(excludedProjects: ["other"]))
        let scope = ReportContext(kind: .quarter, date: jan, filter: .init(folderID: "f"))
        let page = try PeriodPage(index: index, context: scope, now: apr)
        #expect(page.months.map { $0.completed.count } == [1, 1, 0])
        #expect(page.months.map(\.finished) == [0, 0, 0])
        #expect(page.facts.planned == 1 && page.facts.finished == 1)
        #expect(page.facts.completed.count == 2 && page.facts.leaf == 1)
        #expect(page.facts.recorded == 1 && page.facts.minutes == 45)
        let draft = PeriodDraft(highlights: [child.reviewIdentity])
        let result = try page.report(draft: draft, layout: nil)
        #expect(result.body.contains(child.title) && !result.body.contains(hidden.title))
        #expect(result.body.contains("1/2") && result.body.contains(page.facts.rate))
        #expect(throws: (any Error).self) {
            try page.report(draft: .init(highlights: [hidden.reviewIdentity]), layout: nil)
        }
        let partial = try PeriodPage(index: index, context: scope, now: feb)
        #expect(partial.months.count == 2)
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

    @Test func templateCannotPromoteAccess() throws {
        let record = task("example")
        let page = try ProjectDelivery(context: context, catalog: catalog([record]), items: [record],
                                       documents: [], now: date)
        var draft = DeliveryDraft()
        draft.team.summary = "内部保密"
        draft.external.summary = "对外成果"
        draft.external.records.insert(record.reviewIdentity)
        draft.external.layout = ReportLayout(name: "交付", title: "结果", audience: .external,
                                              blocks: [.init(field: .summary, heading: "对外摘要")])
        let report = try page.report(draft, asOf: date)
        #expect(report.title == "结果")
        #expect(report.body.contains(draft.external.summary))
        #expect(!report.body.contains(record.title) && !report.body.contains(draft.team.summary))
        draft.external.layout?.audience = .team
        #expect(throws: (any Error).self) { try page.report(draft, asOf: date) }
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
