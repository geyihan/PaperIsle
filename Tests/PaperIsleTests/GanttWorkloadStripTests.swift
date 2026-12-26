import Foundation
import Testing
@testable import PaperIsle

@Suite("甘特图底部负荷柱状图范围隔离与跨天均摊")
struct GanttWorkloadStripTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    @Test("隐藏项目被排除出负荷统计，多日工期按天均摊分钟并精确记录覆盖任务集")
    func hiddenProjectExcludedAndMultiDayDistributed() throws {
        let pVisible = OmniCatalog.Project(id: "pv", name: "可见项目", folderID: nil)
        let pHidden = OmniCatalog.Project(id: "ph", name: "隐藏项目", folderID: nil)
        let fVisible = PlanFacet(id: "pv", path: ["可见项目"])
        let fHidden = PlanFacet(id: "ph", path: ["隐藏项目"])

        // 2-day task with 240m -> 120m on Mon & 120m on Tue.
        let t1 = PlanItem(title: "开发", planned: monday, project: fVisible, estimatedMinutes: 240, durationDays: 2)
        let tHidden = PlanItem(title: "隐藏任务", planned: monday, project: fHidden, estimatedMinutes: 600, durationDays: 1)

        let catalog = OmniCatalog(folders: [], projects: [pVisible, pHidden], taskIDs: [], parents: [:])
        let period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
        let projection = try GanttProjection.make(
            items: [t1, tHidden], catalog: catalog, preferences: .init(),
            filter: PlanFilter(focus: monday), interval: period.interval, now: monday
        )
        let visibility = GanttVisibility(hidden: ["ph"], hideCompleted: false)
        let listing = try GanttListing(period: period, projection: projection, selection: .init(), visibility: visibility)

        var settings = PlanCapacitySettings()
        settings.dailyWorkMinutes = 100 // 120m > 100m -> Mon & Tue overloaded

        let loads = GanttWorkloadModel.compute(listing: listing, catalog: catalog, settings: settings, calendar: calendar)
        let monLoad = try #require(loads.first { calendar.isDate($0.date, inSameDayAs: monday) })
        let tueLoad = try #require(loads.first { calendar.isDate($0.date, inSameDayAs: try! day(1)) })
        let wedLoad = try #require(loads.first { calendar.isDate($0.date, inSameDayAs: try! day(2)) })

        // Hidden project's 600m task must NOT appear in Monday load.
        #expect(monLoad.minutes == 120 && monLoad.count == 1 && monLoad.coveringTaskIDs == [t1.id] && monLoad.isOverloaded(mode: .hours))
        #expect(tueLoad.minutes == 120 && tueLoad.count == 1 && tueLoad.coveringTaskIDs == [t1.id])
        #expect(wedLoad.minutes == 0 && wedLoad.count == 0 && wedLoad.coveringTaskIDs.isEmpty)
    }
}
