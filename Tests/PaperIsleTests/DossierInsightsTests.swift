import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("项目档案的本机总结与证据边界")
struct DossierInsightsTests {
    private typealias Insights = ProjectDossierInsights
    private typealias F = Sample

    private enum Sample {
        static let now = ActionFixture.now
        static let day = PlanPolicy.calendar.startOfDay(for: now)
        static let tick = OmniTodayIndex.afterDeadline
        static let folder = OmniCatalog.Folder(id: "branch", name: "合成客户", parentID: nil)
        static let project = PlanFacet(id: "selected", path: [folder.name, "样稿交付"])
        static let other = PlanFacet(id: "other", path: project.path)
        static let tag = PlanFacet(id: "checkpoint", path: ["验收节点"])
        static let parent = "parent", child = "child", pending = "pending", prefix = "result_"
        static let library = "合成资料库", material = "样稿清单", title = MeetingNotePolicy.header + "样稿评审"
        static let discussion = "未采纳的评审意见", decision = "保留第二版样稿", body = "仅供内部复核的资料正文"
        static let preamble = [MeetingNotePolicy.discussion, discussion, MeetingNotePolicy.result]
        static let approved = "公开交付说明", truncated = "截断", noHistory = "尚无已确认快照"
        static let titles = ["方案A/B", "[里程碑]", "12/30", "2026/12/30", "报告.md"]
        static let destination = "https://example.invalid/preview"
        static let unit = 1, removalAndRestoration = 2
        static let cycle = "cycle", past = "past", historical = "历史实例"
        static let previousCycle = cycle + ".1", deliveredCycle = cycle + ".2"

        static func task(_ id: String, _ title: String, project: PlanFacet = Sample.project,
                         status: TaskLinkStatus = .open, completed: Date? = nil, planned: Date? = nil,
                         due: Date? = nil, milestone: Bool = false) -> OmniPlanRecord {
            OmniPlanRecord(id: id, title: title, project: project, tags: milestone ? [tag] : [],
                           planned: planned, due: due, completed: completed, status: status)
        }

        static func snapshot(_ tasks: [OmniPlanRecord], parents: [String: String],
                             historical: Set<String> = [], status: OmniCatalog.ProjectStatus = .active) -> OmniSnapshot {
            let projects = [project, other].map {
                OmniCatalog.Project(id: $0.id, name: $0.name, folderID: folder.id, status: status)
            }
            var dates = [String: Date]()
            for task in tasks { dates[task.id] = task.planned }
            var catalog = OmniCatalog(folders: [folder], projects: projects, taskIDs: tasks.map(\.id),
                                      parents: parents, tags: [tag], plannedDates: dates, displayOnly: [])
            if !historical.isEmpty {
                catalog.completionStates = Dictionary(uniqueKeysWithValues: tasks.map {
                    ($0.id, OmniCatalog.CompletionState(repeating: false, past: historical.contains($0.id), modified: nil))
                })
            }
            return OmniSnapshot(items: tasks, catalog: catalog)
        }
    }

    private func page(_ home: URL, tasks: [OmniPlanRecord] = [], previous: [OmniPlanRecord]? = nil,
                      parents: [String: String] = [:], shelves: [Shelf] = [], documents: [EntryKey] = [],
                      blocked: Set<UUID> = [], historical: Set<String> = [],
                      status: OmniCatalog.ProjectStatus = .active) throws
        -> (insights: Insights, delivery: ProjectDelivery, current: DossierHistorySnapshot) {
        let store = PlanStore(home: home)
        if let previous {
            try store.mergeSnapshot(F.snapshot(previous, parents: parents, historical: historical, status: status), links: [],
                                    at: F.now.addingTimeInterval(-F.tick))
        }
        try store.mergeSnapshot(F.snapshot(tasks, parents: parents, historical: historical, status: status),
                                links: [], at: F.now)
        var preferences = store.preferences
        preferences.capacitySettings = .init(milestoneTagID: F.tag.id)
        try store.configure(preferences)
        for key in documents {
            try store.setProjectDocument(key, projectID: F.project.id, linked: true, version: store.generation)
        }
        let context = ReportContext(kind: .project, date: F.day,
                                    filter: .init(project: .project(F.project.id), folderID: F.folder.id))
        let input = try DeliveryInput(store: store, shelves: shelves, context: context, now: F.now)
        let delivery = try input.load()
        let catalog = try #require(store.catalog)
        let project = try #require(catalog.projects.first { $0.id == F.project.id })
        let history = try ProjectDossierHistory(home: home, input: input, delivery: delivery,
                                                catalog: catalog, work: preferences.workScope)
        let timeline = try ProjectDossierTimeline(delivery: delivery, project: project, items: store.items,
                                                  now: input.opened, taskMeta: catalog.taskMeta)
        let decisions = try ProjectDossierDecisions(input: input, delivery: delivery, home: home,
            catalog: catalog, work: preferences.workScope, documents: store.projectDocuments,
            items: store.items, links: [], shelves: shelves, blocked: blocked, pending: [], checkAccess: {})
        let insights = try Insights.build(input: input, delivery: delivery, history: history,
                                          timeline: timeline, decisions: decisions)
        #expect(store.generation == input.version)
        let rows = insights.sections.flatMap(\.items)
        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(rows.allSatisfy { !$0.text.clean.isEmpty && !$0.source.clean.isEmpty })
        return (insights, delivery, history.current)
    }

    private func items(_ topic: Insights.Topic, in summary: Insights) -> [Insights.Item] {
        summary.sections.filter { $0.topic == topic }.flatMap(\.items)
    }

    private func visible(_ summary: Insights) -> String {
        ([summary.coverage] + summary.sections.flatMap { section in
            [section.title] + section.items.flatMap { [$0.text, $0.source] }
        }).joined(separator: PlanReport.Format.newline)
    }

    @Test("实际完成仅取所选项目末级任务，父项、已取消、已失联和同名项目不进入总结")
    func verifiedLeafOnly() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let parent = F.task(F.parent, "汇总阶段", status: .completed, completed: F.now, milestone: true)
        let child = F.task(F.child, "归档定稿", status: .completed, completed: F.now, milestone: true)
        let outside = F.task("outside", "范围外事项", project: F.other, status: .completed, completed: F.now)
        let cancelled = F.task("dropped", "已取消事项", status: .dropped)
        let missing = F.task("missing", "已失联事项", status: .completed, completed: F.now)
        let tasks = [parent, child, outside, cancelled]
        let result = try page(home, tasks: tasks, previous: tasks + [missing], parents: [child.id: parent.id])
        #expect(result.delivery.parents == F.unit && result.delivery.missing == F.unit)
        #expect(result.delivery.totals.completed == F.unit && result.delivery.totals.milestones == F.unit)
        for topic in [Insights.Topic.delivery, .milestone] {
            let rows = items(topic, in: result.insights)
            #expect(rows.count == F.unit)
            let row = try #require(rows.first)
            #expect((row.text + row.source).contains(child.title))
            #expect((row.text + row.source).contains(PlanReport.Format.date(F.now)))
            #expect(!row.source.clean.isEmpty)
        }
        let text = visible(result.insights)
        for hidden in [parent, outside, cancelled, missing] { #expect(!text.contains(hidden.title)) }
        #expect(result.insights.coverage.contains("末级任务") && result.insights.coverage.contains(F.noHistory))
    }

    @Test("缺少或晚于快照的完成日期单列待核，计划日期不能补作完成日期")
    func unverifiedCompletion() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let unknown = F.task("undated", "完成日期缺失", status: .completed, planned: F.day)
        let future = F.task("future", "完成日期超前", status: .completed,
                            completed: F.now.addingTimeInterval(F.tick), planned: F.day)
        let summary = try page(home, tasks: [unknown, future]).insights
        #expect(items(.delivery, in: summary).isEmpty && items(.schedule, in: summary).isEmpty)
        #expect(summary.coverage.contains(DeliveryUI.unknown))
        let risks = items(.risk, in: summary)
        let actions = items(.next, in: summary)
        for task in [unknown, future] {
            #expect(risks.contains { $0.text == task.title && $0.source.contains(DeliveryUI.unknown) })
            #expect(actions.contains { $0.text.contains(task.title) && $0.source.contains(DeliveryUI.unknown) })
        }
    }

    @Test("历史实例及历史父项的子项保留全周期统计，只有本期未完成项进入风险和跟进")
    func historicalFollowUp() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let due = F.now.addingTimeInterval(-F.tick)
        let parent = F.task(F.parent, "历史阶段", due: due)
        let past = F.task(F.past, "旧记录", due: due)
        let child = F.task(F.child, "旧子项", due: due)
        let occurrence = F.task(F.previousCycle, "往期任务", due: due)
        let delivered = F.task(F.deliveredCycle, "往期成果", status: .completed, completed: F.now)
        let undated = F.task("undated", "往期时间待核", status: .completed)
        let live = F.task(F.cycle, "当前任务", due: due)
        let historical: Set<String> = [parent.id, past.id, occurrence.id, delivered.id, undated.id]
        let pending = [past, child, occurrence, live]
        let result = try page(home, tasks: [parent, delivered, undated] + pending,
                              parents: [child.id: parent.id], historical: historical)
        #expect(result.delivery.parents == F.unit && result.current.pending == pending.count)
        #expect(result.current.overdue == pending.count && result.current.undated == F.unit)
        #expect(result.current.completed == F.unit)
        let verified = try #require(items(.delivery, in: result.insights).first)
        #expect(verified.text == delivered.title && verified.source.contains(F.historical))
        #expect(items(.risk, in: result.insights).map(\.text) == [live.title])
        let actions = items(.next, in: result.insights)
        #expect(actions.count == F.unit && actions.first?.text.contains(live.title) == true)
        #expect(result.insights.coverage.contains("未列入当前风险和下一步"))
        var draft = DeliveryDraft()
        draft.external.records = Set(result.delivery.records.map(\.id))
        let report = try result.delivery.report(draft, asOf: F.now)
        #expect(report.body.contains(child.title) && !report.body.contains(F.historical))
    }

    @Test("已完成、已放弃项目的遗留待办不再生成风险或下一步")
    func closedProjects() throws {
        let pending = F.task(F.pending, "遗留待办", due: F.now.addingTimeInterval(-F.tick))
        let done = F.task(F.child, "已有成果", status: .completed, completed: F.now)
        for status in [OmniCatalog.ProjectStatus.done, .dropped] {
            let home = try CompleteAwaitTests.home()
            defer { try? FileManager.default.removeItem(at: home) }
            let result = try page(home, tasks: [pending, done], status: status)
            #expect(result.current.completed == F.unit && result.current.overdue == F.unit)
            #expect(items(.delivery, in: result.insights).map(\.text) == [done.title])
            #expect(items(.risk, in: result.insights).isEmpty && items(.next, in: result.insights).isEmpty)
            #expect(result.insights.coverage.contains("已结束项目"))
        }
    }

    @Test("三次同步撤排再恢复，内部稿与总结只计一次改期，快照保留两条排期记录")
    func restoredSchedule() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let scheduled = F.task(F.pending, "核对样稿", planned: F.day)
        let removed = F.task(scheduled.id, scheduled.title)
        let store = PlanStore(home: home)
        let first = F.now.addingTimeInterval(-F.tick * TimeInterval(F.removalAndRestoration))
        try store.mergeSnapshot(F.snapshot([scheduled], parents: [:]), links: [], at: first)
        let context = ReportContext(kind: .project, date: F.day,
                                    filter: .init(project: .project(F.project.id), folderID: F.folder.id))
        let initial = try DeliveryInput(store: store, shelves: [], context: context, now: F.now).load()
        let result = try page(home, tasks: [scheduled], previous: [removed])
        let row = try #require(result.delivery.records.first)
        #expect(row.changes == F.removalAndRestoration && result.current.moves == row.changes)
        #expect(row.rescheduled == F.unit)
        let summary = try #require(items(.schedule, in: result.insights).first)
        #expect(summary.text.contains("改期 \(F.unit) 次") && summary.text.contains("重新排期 \(F.unit) 次"))
        var draft = DeliveryDraft()
        draft.external.records = [row.id]
        draft.team.records = [row.id]
        let external = try result.delivery.report(draft, asOf: F.now)
        let original = try initial.report(draft, asOf: F.now)
        #expect(external.markdown == original.markdown && !external.body.contains(DeliveryUI.changes))
        draft.audience = .team
        let report = try result.delivery.report(draft, asOf: F.now)
        #expect(report.body.contains(DeliveryUI.changes + String(row.rescheduled)))
        #expect(!report.body.contains(DeliveryUI.changes + String(row.changes)))
    }

    @Test("从两次同步还原推迟，严格区分截止前后，下一步优先逾期的里程碑")
    func reschedulingAndOverdue() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let start = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -PlanPolicy.weekDays, to: F.day))
        let earlier = F.task(F.pending, "核对验收项", planned: start, milestone: true)
        let delayed = F.task(earlier.id, earlier.title, planned: F.day,
                             due: F.now.addingTimeInterval(-F.tick), milestone: true)
        let boundary = F.task("boundary", "截止时刻事项", due: F.now)
        let summary = try page(home, tasks: [boundary, delayed], previous: [boundary, earlier]).insights
        let schedule = items(.schedule, in: summary)
        let change = try #require(schedule.first { $0.text.contains(delayed.title) })
        #expect(change.text.contains(DossierTimelineMoves.Kind.later.label))
        #expect(change.text.contains(PlanReport.Format.date(start)) && change.text.contains(PlanReport.Format.date(F.day)))
        #expect(change.source.contains(PlanReport.Format.date(F.now)))
        let risk = try #require(items(.risk, in: summary).first)
        let next = try #require(items(.next, in: summary).first)
        for row in [risk, next] {
            #expect((row.text + row.source).contains(delayed.title) && !row.source.clean.isEmpty)
        }
        #expect(!items(.risk, in: summary).contains { ($0.text + $0.source).contains(boundary.title) })
        #expect(items(.delivery, in: summary).isEmpty)
    }

    @Test("纪要只摘录可定位的结论，普通资料只列标题，撤销访问后隐藏缓存，对外稿不带总结")
    func verifiedSourcesAndExternalReport() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let base = try LibraryStore.create(at: home.appending(path: F.library), name: F.library)
        var note = try MeetingNote(MeetingFixture.row(), library: base, folder: nil)
        let book = try MeetingBook(home: home).publish(note)
        let lines = F.preamble + [F.decision, MeetingNotePolicy.actions]
        let doc = Document(id: note.key.document, title: F.title, body: lines.joined(separator: PlanReport.Format.newline))
        let material = Document(title: F.material, body: F.body)
        let library = try LibraryStore.save(material, in: LibraryStore.save(doc, in: base))
        note.draft = nil
        _ = try book.publish(note)
        let shelves = [Shelf(library: library, mode: .readOnly)]
        let keys = [note.key, EntryKey(library: library.id, document: material.id)]
        let result = try page(home, shelves: shelves, documents: keys)
        let decisions = items(.decision, in: result.insights)
        #expect(decisions.map(\.text) == [F.decision])
        let source = try #require(decisions.first?.source)
        #expect(source.contains(F.title) && source.contains("第 \(F.preamble.count + F.unit) 行"))
        #expect(items(.material, in: result.insights).map(\.text) == [F.material])
        let text = visible(result.insights)
        #expect(!text.contains(F.discussion) && !text.contains(F.body))
        var draft = DeliveryDraft()
        draft.external.summary = F.approved
        let external = try result.delivery.report(draft, asOf: F.now)
        #expect(external.markdown.contains(F.approved))
        for hidden in [F.decision, F.title, F.material, F.body, result.insights.coverage] {
            #expect(!external.markdown.contains(hidden))
        }
        let restricted = try page(home, shelves: shelves, documents: keys, blocked: [library.id]).insights
        #expect(items(.decision, in: restricted).isEmpty && items(.material, in: restricted).isEmpty)
        let redacted = visible(restricted)
        for hidden in [F.decision, F.title, F.material, F.body] { #expect(!redacted.contains(hidden)) }
    }

    @Test("达到上限时保留全组，再增加一项明确标注截断，交付统计保持全量")
    func displayLimit() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let tasks = (Int.zero..<Insights.sectionLimit).map {
            F.task(F.prefix + String($0), "合成成果\($0)", status: .completed, completed: F.now)
        }
        let exact = try page(home, tasks: tasks).insights
        #expect(items(.delivery, in: exact).count == Insights.sectionLimit)
        #expect(!exact.coverage.contains(F.truncated))
        let extra = F.task("extra", "额外成果", status: .completed, completed: F.now)
        let overflow = try page(home, tasks: tasks + [extra])
        #expect(overflow.delivery.totals.completed == tasks.count + F.unit)
        #expect(items(.delivery, in: overflow.insights).count == Insights.sectionLimit)
        #expect(overflow.insights.coverage.contains(F.truncated))
    }

    @Test("空项目只交代覆盖范围，不凭空生成成果、决策、风险或下一步")
    func emptyProject() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let summary = try page(home).insights
        #expect(summary.sections.isEmpty)
        #expect(summary.coverage.contains("末级任务") && summary.coverage.contains(F.noHistory))
    }

    @Test("保留标题中的方案、标记、日期和扩展名，截断前仍检查完整文字")
    func safeExcerpts() throws {
        typealias Evidence = DossierInsightsEvidence
        let limit = try #require(F.titles.map(\.count).max())
        for title in F.titles { #expect(Evidence.excerpt(title, limit: limit) == title) }
        let long = String(repeating: "稿", count: limit + F.unit)
        let excerpt = try #require(Evidence.excerpt(long, limit: limit))
        #expect(excerpt.count == limit && excerpt.hasPrefix(Evidence.excerptPrefix))
        #expect(excerpt.hasSuffix(Evidence.ellipsis))
        #expect(Evidence.excerpt(long + F.destination, limit: limit) == nil)
        #expect(Evidence.excerpt(long, limit: .zero) == nil)
    }
}
