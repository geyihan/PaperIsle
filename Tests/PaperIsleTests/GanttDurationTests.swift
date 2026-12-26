import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图工期推导、缓冲、超期与里程碑")
struct GanttDurationTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    @Test("工期优先级：显式 durationDays > estimatedMinutes 换算 > 默认 1 天，正确判定缓冲、超期与冲突")
    func durationPriorityAndStates() throws {
        var settings = PlanCapacitySettings()
        settings.dailyWorkMinutes = 360 // 6h/day

        // 1. Explicit durationDays wins over estimatedMinutes.
        let explicit = PlanItem(title: "显式工期", planned: monday, due: try day(5),
                                estimatedMinutes: 60, durationDays: 3)
        let s1 = try #require(GanttScheduleSpan.resolve(for: explicit, planned: monday, catalog: nil, settings: settings))
        let day2 = try day(2)
        #expect(s1.durationDays == 3 && s1.estimatedEnd == day2)
        #expect(s1.hasBuffer && !s1.overrunsDue && !s1.conflict)

        // 2. Derived from estimatedMinutes (600m / 360m = ceil 1.67 = 2 days).
        let derived = PlanItem(title: "按小时推导", planned: monday, due: try day(0), estimatedMinutes: 600)
        let s2 = try #require(GanttScheduleSpan.resolve(for: derived, planned: monday, catalog: nil, settings: settings))
        let day1 = try day(1)
        #expect(s2.durationDays == 2 && s2.estimatedEnd == day1)
        #expect(!s2.hasBuffer && s2.overrunsDue && s2.overrunDays == 1 && !s2.conflict)

        // 3. Unfilled duration & estimate defaults to 1-day block + buffer to due (new semantics, no legacy bar).
        let fallback = PlanItem(title: "未填工期", planned: monday, due: try day(4))
        let s3 = try #require(GanttScheduleSpan.resolve(for: fallback, planned: monday, catalog: nil, settings: settings))
        #expect(s3.durationDays == 1 && s3.estimatedEnd == monday && s3.hasBuffer)

        // 4. Conflict (planned > due): never draws reversed span.
        let conflict = PlanItem(title: "倒挂", planned: try day(3), due: try day(1))
        let s4 = try #require(GanttScheduleSpan.resolve(for: conflict, planned: try day(3), catalog: nil, settings: settings))
        #expect(s4.conflict && !s4.hasBuffer && !s4.overrunsDue)
    }

    @Test("里程碑、项目截止警示与关联文档计数正确投影")
    func milestoneProjectDueAndLinkedDocs() throws {
        let mTag = PlanFacet(id: "tag_ms", path: ["里程碑"])
        var prefs = PlanPreferences()
        var cap = PlanCapacitySettings()
        cap.milestoneTagID = mTag.id
        prefs.capacitySettings = cap

        let proj = OmniCatalog.Project(id: "p1", name: "版本发布", folderID: nil, status: .active, dueDate: try day(2))
        let facet = PlanFacet(id: "p1", path: ["版本发布"])
        let docKey = EntryKey(library: UUID(), document: UUID())

        let longTask = PlanItem(title: "主功能", origin: .omniFocus, planned: monday, project: facet,
                                remoteID: "r1", remotePlan: monday, durationDays: 5)
        let msByTag = PlanItem(title: "评审节点", origin: .omniFocus, planned: try day(2), project: facet,
                               tags: [mTag], remoteID: "r2", remotePlan: try day(2))
        let msLocal = PlanItem(title: "发版验收", planned: try day(2), key: docKey, project: facet, milestone: true)

        let catalog = OmniCatalog(
            folders: [], projects: [proj], taskIDs: ["r1", "r2"], parents: [:], tags: [mTag],
            plannedDates: ["r1": monday, "r2": try day(2)], displayOnly: [],
            completionStates: [
                "r1": .init(repeating: false, past: false, modified: nil),
                "r2": .init(repeating: false, past: false, modified: nil)
            ]
        )
        let period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
        let projection = try GanttProjection.make(
            items: [longTask, msByTag, msLocal], catalog: catalog, preferences: prefs,
            filter: PlanFilter(focus: monday), interval: period.interval, now: monday,
            projectDocuments: ["p1": [docKey]]
        )
        let group = try #require(projection.projects.first { $0.id == "p1" })
        #expect(group.dueDate == (try day(2)))
        #expect(group.exceedsProjectDue == true)
        #expect(group.linkedDocumentCount == 1)

        let rowTagMS = try #require(group.rows.first { $0.id == msByTag.id })
        let rowLocalMS = try #require(group.rows.first { $0.id == msLocal.id })
        #expect(rowTagMS.isMilestone && rowLocalMS.isMilestone && rowLocalMS.linkedDocumentCount == 1)
    }
}
