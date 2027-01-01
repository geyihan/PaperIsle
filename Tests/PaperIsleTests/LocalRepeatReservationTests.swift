import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("本机重复任务的整项连续排期")
struct LocalRepeatReservationTests {
    private enum Sample {
        static let monday = "2026-12-28", project = "阅读", title = "整理读书笔记", ordinary = "检查引文"
        static let estimate = PlanCapacitySettings.defaultBlock
        static let spent = 10, single = 1
        static let short = PlanCapacitySettings.estimatedRange.lowerBound
    }

    private let day: Date
    private let now: Date

    init() throws {
        let start = try WeekPolicy.decode(Sample.monday)
        day = start
        now = try #require(PlanCapacitySettings().workdayStart.exactDate(on: start))
    }

    private func task(on date: Date, estimate: Int? = Sample.estimate, logged: Bool = true) throws -> PlanItem {
        var item = PlanItem(title: Sample.title, planned: date, original: date, project: try .local(Sample.project),
                            estimatedMinutes: estimate)
        item.localRepeat = LocalRepeat(seriesID: item.id, frequency: .weekdays)
        if logged {
            let seconds = Sample.spent * PlanWorkPolicy.secondsPerMinute
            let span = PlanWorkSpan(start: now.addingTimeInterval(-TimeInterval(seconds)), end: now)
            try item.recordWork(.init(kind: .manual, spans: [span]))
        }
        try item.validate()
        return item
    }

    @Test("已记录实耗的安排下次与今日定时均生成整项预览，项目分段偏好不改估时")
    func wholeOccurrence() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let prior = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -Sample.single, to: day))
        for source in [SmartBatchInput.Source.nextSession, .todaySession] {
            let item = try task(on: source == .nextSession ? prior : day)
            let project = try #require(item.project)
            let input = SmartBatchInput(source: source, day: now, version: UUID(), omniEnabled: false,
                                        items: [item], now: now)
            var draft = SmartBatchPanelDraft(input: input)
            let request = try draft.request(for: input)
            #expect(request.selected == [item.id] && request.minutes.isEmpty && request.remaining.isEmpty)
            func preview() throws -> SmartBatchPlan {
                try SmartBatchPlan(request: request, now: now, feed: .init(status: .off), enabled: false,
                                   readable: false, items: [item], catalog: nil, preferences: .init(),
                                   dependencies: [], archive: .init(home: home),
                                   projectOptions: [project.id: .init(mode: .split)])
            }
            let plan = try preview()
            let row = try #require(plan.rows.first)
            #expect(row.slots.count == Sample.single && row.minutes == Sample.estimate)
            let updates = try plan.updates(refreshed: preview(), now: now)
            let next = try #require(updates.first)
            #expect(next.id == item.id && next.localRepeat == item.localRepeat && next.scheduleParts == nil)
            #expect(next.plannedClock != nil && next.estimatedMinutes == item.estimatedMinutes)
            #expect(next.workLog == item.workLog && input.items == [item])
            draft.durations[item.id] = String(Sample.estimate - Sample.spent)
            #expect(throws: Problem.self) { try draft.request(for: input) }
            draft.durations.removeAll()
            draft.reservations[item.id] = String(Sample.spent)
            #expect(throws: Problem.self) { try draft.request(for: input) }
        }
    }

    @Test("收尾仅补缺口时排除需部分预约的期次，普通任务仍按剩余时间顺延")
    func onlyKnownGaps() throws {
        let partial = try task(on: day)
        let unestimated = try task(on: day, estimate: nil, logged: false)
        let short = try task(on: day, estimate: Sample.short, logged: false)
        let whole = try task(on: day, logged: false)
        let normal = PlanItem(title: Sample.ordinary, planned: day, original: day,
                              estimatedMinutes: Sample.estimate, actualMinutes: Sample.spent)
        let excluded = [partial, unestimated, short]
        let input = SmartBatchInput(source: .evening, day: day, version: UUID(), omniEnabled: false,
                                    items: excluded + [whole, normal], now: now)
        for item in excluded {
            #expect(input.exclusion(item) == DayClosingDecision.wholeOccurrence.label)
            #expect(!input.initialSelection(item))
        }
        let request = try SmartBatchPanelDraft(input: input).request(for: input)
        #expect(request.selected == [normal.id, whole.id])
        #expect(request.minutes == [normal.id: Sample.estimate - Sample.spent])
        #expect(request.remaining.isEmpty)
    }

    @Test("下周整项改期须主动勾选，已固定、已排未来和耗尽估时不能误排")
    func explicitNextWeek() throws {
        let target = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
        let partial = try task(on: day)
        var pinned = try task(on: day)
        pinned.schedulePinned = true
        let future = try task(on: target, logged: false)
        let spent = try task(on: day, estimate: Sample.spent)
        let input = SmartBatchInput(source: .nextWeek, day: target, version: UUID(), omniEnabled: false,
                                    items: [partial, pinned, future, spent], now: now)
        var draft = SmartBatchPanelDraft(input: input)
        #expect(draft.selected.isEmpty && input.exclusion(partial) == nil)
        for blocked in [pinned, future, spent] { #expect(input.exclusion(blocked) != nil) }
        draft.select(partial.id, checked: true)
        let request = try draft.request(for: input)
        #expect(request.selected == [partial.id] && request.minutes.isEmpty && request.remaining.isEmpty)
    }
}
