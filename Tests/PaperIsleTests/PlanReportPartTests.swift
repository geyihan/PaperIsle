import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct PlanReportPartTests {
    private enum Example {
        static let title = "装饰器练习"
        static let note = "练习的私有备注"
        static let first = "2024-02-26 09:00–09:40"
        static let second = "2024-02-26 20:00–20:20"
        static let third = "2024-02-29 19:00–20:00"
        static let fourth = "2024-03-01 23:00–24:00"
        static let nextWeek = "2024-03-04 20:00–20:30"

        static func day(_ month: Int, _ day: Int) throws -> Date {
            try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2024, month: month, day: day)))
        }

        static func task() throws -> PlanItem {
            let monday = try day(2, 26)
            var task = PlanItem(title: title, original: monday, note: note)
            try task.setScheduleParts([
                .init(day: monday, clock: .init(hour: 9, minute: .zero), minutes: 40),
                .init(day: monday, clock: .init(hour: 20, minute: .zero), minutes: 20),
                .init(day: try day(2, 29), clock: .init(hour: 19, minute: .zero), minutes: 60),
                .init(day: try day(3, 1), clock: .init(hour: 23, minute: .zero), minutes: 60),
                .init(day: try day(3, 4), clock: .init(hour: 20, minute: .zero), minutes: 30)
            ])
            return task
        }
    }

    @Test func weeklyExportAndWritingMaterialUseOneRowWithAllVisibleParts() throws {
        let item = try Example.task()
        let filter = PlanFilter(focus: try Example.day(2, 29))
        let page = try PlanProjection.make(items: [item], preferences: .init(), filter: filter)
        #expect(page.days.filter { !$0.items.isEmpty }.count == 3)
        #expect(page.rows == [item])
        let report = try PlanReport.make(page: page, filter: filter, group: .tag)
        let material = try PlanReport.writingMaterial(page: page, filter: filter)
        for text in [report.markdown, material] {
            #expect(text.contains("计划内完成 0/1 项"))
            for field in [Example.title, Example.first, Example.second, Example.third, Example.fourth] {
                #expect(text.components(separatedBy: field).count == 2)
            }
            #expect(!text.contains(Example.nextWeek))
            #expect(!text.contains(Example.note))
            #expect(!text.contains(item.id.uuidString))
        }
        #expect(!report.markdown.contains("### 2024-02-29"))
    }

    @Test func periodClipsReservationsAndReviewKeepsOriginalDay() throws {
        let item = try Example.task()
        let leapDay = try Example.day(2, 29), next = try Example.day(3, 4)
        let cases: [(PlanFilter, [String])] = [
            (.init(scope: .day, focus: leapDay), [Example.third]),
            (.init(scope: .month, focus: leapDay), [Example.first, Example.second, Example.third]),
            (.init(scope: .week, focus: next), [Example.nextWeek]),
            (.init(scope: .review, focus: leapDay), [Example.first, Example.second, Example.third, Example.fourth])
        ]
        let all = [Example.first, Example.second, Example.third, Example.fourth, Example.nextWeek]
        for (filter, expected) in cases {
            let page = try PlanProjection.make(items: [item], preferences: .init(), filter: filter)
            let report = try PlanReport.make(page: page, filter: filter, group: .tag)
            #expect(report.body.components(separatedBy: Example.title).count == 2)
            for field in all {
                #expect(report.body.contains(field) == expected.contains(field))
            }
        }
        let review = PlanFilter(scope: .review, focus: next)
        let page = try PlanProjection.make(items: [item], preferences: .init(), filter: review)
        #expect(page.rows.isEmpty)
    }

    @Test func repeatedTaskIDInSourceAndStalePeriodAreRejected() throws {
        let item = try Example.task()
        let filter = PlanFilter(focus: try Example.day(2, 26))
        #expect(throws: Problem.self) {
            let page = try PlanProjection.make(items: [item, item], preferences: .init(), filter: filter)
            _ = try PlanReport.make(page: page, filter: filter, group: .tag)
        }
        let page = try PlanProjection.make(items: [item], preferences: .init(), filter: filter)
        let stale = PlanFilter(focus: try Example.day(3, 4))
        #expect(throws: Problem.self) { try PlanReport.writingMaterial(page: page, filter: stale) }
        #expect(throws: Problem.self) { try PlanReport.make(page: page, filter: stale, group: .tag) }
    }
}
