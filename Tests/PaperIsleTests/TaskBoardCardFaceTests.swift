import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("看板卡片显示与只读边界")
struct TaskBoardCardFaceTests {
    private enum Sample {
        static let title = "练习笔记"
        static let day = "2026-12-28"
        static let clock = PlanClock(hour: 10, minute: .zero)
        static let duration = PlanClock.minutesPerHour / 2
        static let estimate = PlanClock.minutesPerHour * 2
    }

    private func card(_ item: PlanItem) -> TaskBoardScope.Card {
        .init(item: item, parent: nil, action: nil, deadline: item.due, execution: item.status,
              estimatedMinutes: item.estimatedMinutes)
    }

    @Test("仅有估时与分段不产生实际用时，跨日的两段投入只展示本日一段")
    func actualInDisplayedDay() throws {
        let day = try WeekPolicy.decode(Sample.day)
        let dates = PlanFilter(scope: .week, focus: day).dates
        let next = try #require(dates.first { $0 > day })
        let parts = [day, next].map { PlanSchedulePart(day: $0, clock: Sample.clock, minutes: Sample.duration) }
        var item = PlanItem(title: Sample.title, estimatedMinutes: Sample.estimate)
        try item.setScheduleParts(parts)
        let period = TaskBoardPeriod(focus: day)
        let spans = try parts.map { part -> PlanWorkSpan in
            let interval = try part.interval()
            return PlanWorkSpan(start: interval.start, end: interval.end)
        }
        let now = try #require(spans.last?.end)
        func detail(_ row: TaskBoardScope.Card) -> TaskBoardCardDetail {
            .init(row, metrics: period.metrics(for: row, now: now), period: period)
        }
        let empty = detail(card(item))
        #expect(empty.actual == nil && empty.time != nil && empty.schedule != nil)
        try item.recordWork(.init(kind: .manual, spans: spans))
        let logged = detail(card(item))
        let actual = try #require(logged.actual)
        let seconds = Sample.duration * PlanWorkPolicy.secondsPerMinute
        #expect(actual.contains(PlanWorkFormat.duration(seconds)))
        #expect(logged.time?.contains(actual) == true && logged.time != actual)
        #expect(item.actualSeconds == seconds * spans.count)
    }

    @Test("历史实例与已关闭项目均为只读，普通完成卡仍可由调用方提供重开入口")
    func lockedRows() {
        var row = card(PlanItem(title: Sample.title, status: .done))
        #expect(row.readOnlyHint == nil)
        row.closedProject = true
        #expect(row.readOnlyHint == TaskBoardUI.closedHint)
        row.isHistorical = true
        #expect(row.readOnlyHint == OmniCompletionAccess.history.message)
        row.closedProject = false
        #expect(row.readOnlyHint == OmniCompletionAccess.history.message)
    }
}
