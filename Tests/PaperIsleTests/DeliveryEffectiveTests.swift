import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("交付报告的里程碑与计划估时")
struct DeliveryEffectiveTests {
    private enum Sample {
        static let project = PlanFacet(id: "delivery", path: ["样例项目"])
        static let entry = OmniCatalog.Project(id: project.id, name: project.name, folderID: nil)
        static let tag = PlanFacet(id: "checkpoint", path: ["验收节点"])
        static let title = "复核"
        static let current = "cycle"
        static let previous = current + ".0"
        static let unestimated = current + ".1"
        static let synced = PlanClock.minutesPerHour
        static let overrideMinutes = PlanCapacitySettings.estimatedRange.lowerBound
        static let previousMinutes = PlanCapacitySettings.defaultBlock
    }

    private let day = PlanPolicy.calendar.startOfDay(for: .now)
    private var context: ReportContext {
        .init(kind: .project, date: day, filter: .init(project: .project(Sample.project.id)))
    }

    private func catalog(estimate: Int = Sample.synced) -> OmniCatalog {
        OmniCatalog(folders: [], projects: [Sample.entry], taskIDs: [Sample.current], parents: [:],
                    tags: [Sample.tag], plannedDates: [:], displayOnly: [],
                    taskMeta: [Sample.current: .init(estimatedMinutes: estimate)])
    }

    @MainActor @Test("交付输入冻结容量设置，标签解绑后旧稿失效，读取不改计划")
    func frozenInput() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let task = OmniPlanRecord(id: Sample.current, title: Sample.title, project: Sample.project,
                                  tags: [Sample.tag], planned: nil, due: nil, completed: nil, status: .open)
        try store.mergeSnapshot(.init(items: [task], catalog: catalog()), links: [], at: day)
        let original = store.preferences
        var configured = original
        configured.capacitySettings = .init(milestoneTagID: Sample.tag.id)
        try store.configure(configured)
        let input = try DeliveryInput(store: store, shelves: [], context: context, now: day)
        try store.configure(original)
        let file = home.appending(path: PlanArchivePolicy.file)
        let bytes = try Data(contentsOf: file)
        let frozen = try input.load()
        let row = try #require(frozen.records.first)
        #expect(row.milestone && frozen.totals.milestones == 1)
        #expect(row.estimate == Sample.synced && frozen.totals.estimatedMinutes == Sample.synced)
        #expect(row.actual == nil && frozen.totals.actualCount == .zero)
        #expect(throws: Problem.self) { try input.source.check(store: store, shelves: []) }
        let latest = try DeliveryInput(store: store, shelves: [], context: context, now: day).load()
        #expect(latest.records.first?.milestone == false && latest.totals.milestones == .zero)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test("按执行实例取同步估时，本地覆盖优先，缺失保持未记录，明细与汇总一致")
    func occurrenceMetrics() throws {
        let settings = PlanCapacitySettings(milestoneTagID: Sample.tag.id)
        let active = PlanItem(reviewID: UUID(), title: Sample.title, origin: .omniFocus, project: Sample.project,
                              tags: [Sample.tag], remoteID: Sample.current,
                              estimatedMinutes: Sample.overrideMinutes, milestone: true)
        let past = PlanItem(reviewID: UUID(), title: Sample.title, origin: .omniFocus, status: .done,
                            completed: day, project: Sample.project, tags: [Sample.tag], remoteID: Sample.previous,
                            durationDays: PlanCapacitySettings.durationDaysRange.lowerBound)
        let unknown = PlanItem(reviewID: UUID(), title: Sample.title, origin: .omniFocus, status: .done,
                               completed: day, project: Sample.project, remoteID: Sample.unestimated)
        let items = [active, past, unknown]
        let ids = items.compactMap(\.remoteID)
        let states = ids.map { ($0, OmniCatalog.CompletionState(repeating: true, past: $0 != Sample.current, modified: nil)) }
        let directory = OmniCatalog(folders: [], projects: [Sample.entry], taskIDs: ids, parents: [:],
                                    tags: [Sample.tag], plannedDates: [:], displayOnly: [],
                                    completionStates: Dictionary(uniqueKeysWithValues: states),
                                    taskMeta: [Sample.current: .init(estimatedMinutes: Sample.synced),
                                               Sample.previous: .init(estimatedMinutes: Sample.previousMinutes),
                                               Sample.unestimated: .init()])
        let page = try ProjectDelivery(context: context, catalog: directory, items: items, settings: settings, now: day)
        #expect(page.records.count == items.count)
        for item in items {
            let row = try #require(page.records.first { $0.id == item.reviewIdentity })
            #expect(row.milestone == GanttScheduleSpan.isMilestone(item, settings: settings))
            #expect(row.estimate == PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: directory))
        }
        let measured = [active.reviewIdentity, past.reviewIdentity]
        #expect(Set(page.records.filter(\.milestone).map(\.id)) == Set(measured))
        #expect(page.totals.milestones == measured.count)
        #expect(page.totals.estimatedCount == measured.count)
        #expect(page.totals.estimatedCount == page.records.compactMap(\.estimate).count)
        #expect(page.totals.estimatedMinutes == Sample.overrideMinutes + Sample.previousMinutes)
        #expect(page.totals.actualMinutes == .zero && page.totals.actualCount == .zero)
        let repeated = try DeliveryTotals(items: items + [past], catalog: directory, settings: settings, now: day)
        #expect(repeated == page.totals)

        var draft = DeliveryDraft()
        draft.team.records = [past.reviewIdentity]
        draft.external.records = draft.team.records
        let external = try page.report(draft, asOf: day)
        #expect(!external.body.contains(DeliveryUI.estimate))
        draft.audience = .team
        let team = try page.report(draft, asOf: day)
        #expect(team.body.contains(DeliveryUI.estimate + String(Sample.previousMinutes) + DeliveryUI.minutes))
        #expect(team.body.contains(DeliveryUI.coverage(DeliveryUI.estimate, page.totals.estimatedMinutes,
                                                       page.totals.estimatedCount, page.totals.count)))
    }

    @Test("旧目录不补造估时，越界同步值和非法标签拒绝统计")
    func legacyAndInvalidInputs() throws {
        let task = PlanItem(title: Sample.title, origin: .omniFocus, project: Sample.project,
                            tags: [Sample.tag], remoteID: Sample.current)
        let legacy = OmniCatalog(folders: [], projects: [Sample.entry], taskIDs: [Sample.current], parents: [:])
        let page = try ProjectDelivery(context: context, catalog: legacy, items: [task], now: day)
        let row = try #require(page.records.first)
        #expect(!row.milestone && row.estimate == nil)
        #expect(page.totals.estimatedCount == .zero && page.totals.estimatedMinutes == .zero)
        for minutes in [Int.zero, Int.max] {
            let broken = catalog(estimate: minutes)
            #expect(throws: Problem.self) {
                try ProjectDelivery(context: context, catalog: broken, items: [task], now: day)
            }
            #expect(throws: Problem.self) { try DeliveryTotals(items: [task], catalog: broken, now: day) }
        }
        let invalid = PlanCapacitySettings(milestoneTagID: "")
        #expect(throws: Problem.self) {
            try ProjectDelivery(context: context, catalog: legacy, items: [task], settings: invalid, now: day)
        }
        #expect(throws: Problem.self) { try DeliveryTotals(items: [task], settings: invalid, now: day) }
    }
}
