import Foundation
import Testing
@testable import PaperIsle

@Suite("甘特图基线对比（初始计划与周快照精确身份匹配）")
struct GanttBaselineTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    @Test("临时基线只捕获可见排期，移动和缩短后仍按原工期对比")
    func captureVisibleRows() throws {
        var task = PlanItem(title: "排期", planned: monday, durationDays: 4)
        let period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
        func project(_ item: PlanItem) throws -> GanttProjection {
            try GanttProjection.make(items: [item], catalog: nil, preferences: .init(),
                filter: PlanFilter(focus: monday), interval: period.interval, now: monday)
        }
        let initial = try project(task)
        let listing = try GanttListing(period: period, projection: initial, selection: .init())
        let saved = GanttBaselineCapture(listing: listing)
        var folded = GanttSelection()
        folded.folded.insert(GanttProjection.projectKey(for: task))
        let hidden = try GanttListing(period: period, projection: initial, selection: folded)
        #expect(GanttBaselineCapture(listing: hidden).spans.isEmpty)
        task.planned = try day(2)
        task.durationDays = 1
        let rows = try project(task).projects.flatMap(\.rows)
        let marks = GanttBaselineEngine.resolve(mode: .captured, rows: rows, weeks: [], capture: saved)
        let end = try day(3)
        #expect(marks[task.id]?.endDay == end && marks[task.id]?.deltaDays == 2)
    }

    @Test("初始计划模式仅标记发生偏移的任务，周快照模式严格按 reviewIdentity 匹配不按标题误配")
    func originalAndWeekSnapshotBaselines() throws {
        let delayed = PlanItem(title: "同名任务", planned: try day(3), original: monday, durationDays: 2)
        let sameTitleDifferentID = PlanItem(title: "同名任务", planned: try day(4), original: try day(4))
        let ahead = PlanItem(title: "提前任务", planned: monday, original: try day(2))

        let period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
        let projection = try GanttProjection.make(
            items: [delayed, sameTitleDifferentID, ahead], catalog: nil, preferences: .init(),
            filter: PlanFilter(focus: monday), interval: period.interval, now: monday
        )
        let rows = projection.projects.flatMap(\.rows)

        // 1. Original plan mode.
        let origMap = GanttBaselineEngine.resolve(mode: .originalPlan, rows: rows, weeks: [], calendar: calendar)
        #expect(origMap[delayed.id]?.deltaDays == 3 && origMap[delayed.id]?.badgeText == "+3d")
        #expect(origMap[ahead.id]?.deltaDays == -2 && origMap[ahead.id]?.badgeText == "-2d")
        #expect(origMap[sameTitleDifferentID.id] == nil)

        // 2. Week snapshot mode: only `delayed` exists in snapshot; `sameTitleDifferentID` shares title but MUST NOT match!
        var snapshotItem = delayed
        snapshotItem.planned = try day(1)
        snapshotItem.durationDays = 4
        let snapshot = try WeekSnapshot.capture(items: [snapshotItem], start: monday, at: monday)
        let snapMap = GanttBaselineEngine.resolve(mode: .weekSnapshot(monday), rows: rows, weeks: [snapshot], calendar: calendar)
        let expectedBase = try day(1)
        let expectedEnd = try day(4)
        #expect(snapMap[delayed.id]?.endDay == expectedEnd)
        #expect(snapMap[delayed.id]?.startDay == expectedBase)
        #expect(snapMap[delayed.id]?.deltaDays == 2 && snapMap[delayed.id]?.badgeText == "+2d")
        #expect(snapMap[sameTitleDifferentID.id] == nil)
    }
}
