import Foundation
import Testing
@testable import PaperIsle

@Suite("跨视图快速改期预设与截止冲突保护")
struct QuickRescheduleTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    @Test("预设日期按周一开周精确计算，晚于截止日的预设自动置灰并附原因")
    func presetsAndDeadlineProtection() throws {
        // Item planned on Monday with due on Wednesday (offset +2).
        let item = PlanItem(title: "提交样稿", planned: monday, due: try day(2))
        let choices = QuickRescheduleModel.choices(for: item, today: monday, calendar: calendar)
        let byOption = Dictionary(uniqueKeysWithValues: choices.map { ($0.option, $0) })

        #expect(byOption[.today]?.targetDay == monday && byOption[.today]?.disabled == false)
        #expect(byOption[.tomorrow]?.targetDay == (try day(1)) && byOption[.tomorrow]?.disabled == false)
        #expect(byOption[.dayAfter]?.targetDay == (try day(2)) && byOption[.dayAfter]?.disabled == false)
        // Weekend (+5), Next Monday (+7), +3d (+3), +1w (+7) all exceed Wednesday due -> disabled!
        #expect(byOption[.weekend]?.disabled == true && byOption[.weekend]?.reason == "晚于截止日")
        #expect(byOption[.nextMonday]?.disabled == true && byOption[.nextMonday]?.reason == "晚于截止日")
        #expect(byOption[.plus3Days]?.disabled == true)
        #expect(byOption[.plus1Week]?.disabled == true)
        // Clear is enabled because item.planned != nil.
        #expect(byOption[.clear]?.disabled == false && byOption[.clear]?.targetDay == nil)

        // Unscheduled item disables Clear.
        let unscheduled = PlanItem(title: "未排期")
        let uChoices = QuickRescheduleModel.choices(for: unscheduled, today: monday, calendar: calendar)
        #expect(uChoices.first { $0.option == .clear }?.disabled == true)
    }
}
