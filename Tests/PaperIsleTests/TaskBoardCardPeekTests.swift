import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("看板卡片 Peek 预览")
struct TaskBoardCardPeekTests {
    private enum Sample {
        static let title = "整理  周报"
        static let project = PlanFacet(id: "project", path: ["客户", "交付"])
        static let parent = "  本周重点  "
    }

    private func card(_ item: PlanItem, parent: String? = Sample.parent,
                      action: ActionState? = .ready) -> TaskBoardScope.Card {
        .init(item: item, parent: parent, action: action, deadline: item.due, execution: item.status,
              estimatedMinutes: item.estimatedMinutes)
    }

    @Test("预览按固定顺序展示排期、分段、用时和日期")
    func detailLines() throws {
        let day = try WeekPolicy.decode("2026-12-28")
        var item = PlanItem(title: "  \(Sample.title)  ", planned: day, due: day.addingTimeInterval(86_400 * 2),
                            project: Sample.project, estimatedMinutes: PlanClock.minutesPerHour)
        try item.setScheduleParts([
            PlanSchedulePart(day: day, clock: PlanClock(hour: 10, minute: .zero), minutes: 30),
            PlanSchedulePart(day: day.addingTimeInterval(86_400), clock: PlanClock(hour: 11, minute: .zero), minutes: 30)
        ])
        let row = card(item)
        let period = TaskBoardPeriod(unit: .week, focus: day)
        let detail = TaskBoardCardDetail(row, metrics: period.metrics(for: row, now: day), period: period)
        let data = TaskBoardCardPeekData(row: row, detail: detail)
        #expect(data.title == Sample.title)
        #expect(data.parent == "本周重点")
        #expect(data.project == Sample.project.fullName)
        #expect(data.detailLines == [detail.schedule, detail.slots, detail.time, detail.date].compactMap { value in
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        })
        #expect(data.detailLines.count >= 3)
        #expect(data.status == nil)
        #expect(data.accessibilityValue.contains(data.detailLines[0]))
    }

    @Test("没有详情时完成卡回退到完成状态")
    func completedFallback() {
        let row = card(PlanItem(title: Sample.title, status: .done), parent: nil)
        let data = TaskBoardCardPeekData(row: row, detail: nil)
        #expect(data.parent == nil)
        #expect(data.status == TaskBoardPolicy.finished)
        #expect(data.detailLines.isEmpty)
    }

    @Test("空标题、空项目和空状态使用稳定兜底文案")
    func normalization() {
        let row = card(PlanItem(title: " \n\t", origin: .local, project: nil), parent: " \n")
        let data = TaskBoardCardPeekData(row: row, detail: nil)
        #expect(data.title == TaskBoardCardPeekUI.emptyTitle)
        #expect(data.project == PlanOrigin.local.label)
        #expect(data.parent == nil)
        #expect(data.status == ActionState.ready.boardLabel)
        #expect(data.accessibilityLabel == "任务预览 · " + TaskBoardCardPeekUI.emptyTitle)
        #expect(data.accessibilityValue.contains(PlanOrigin.local.label))
    }

    @Test("预览数据值可安全传递并保持等价")
    func sendableValue() {
        let row = card(PlanItem(title: Sample.title, origin: .omniFocus), parent: nil, action: nil)
        let first = TaskBoardCardPeekData(row: row, detail: nil)
        let second = TaskBoardCardPeekData(row: row, detail: nil)
        #expect(first == second)
        #expect(first.status == PlanPolicy.unknown)
    }
}
