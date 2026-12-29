import Foundation
import Testing
@testable import PaperIsle

@Suite("今日摘要与进展续接")
struct TodayOverviewTests {
    private enum Sample {
        static let monday = "2026-12-28", workshop = "实验与复习", work = "整理文档", report = "审阅"
        static let next = "核对例题", note = "已整理资料", absent = "未匹配条目"
        static let period = 30, spent = 10, estimate = 180
        static let early = PlanClock(hour: 9, minute: .zero), late = PlanClock(hour: 14, minute: .zero)
        static let single = 1, pair = 2
    }

    private let today: Date, now: Date
    init() throws {
        let date = try WeekPolicy.decode(Sample.monday)
        today = date
        now = try #require(Sample.early.exactDate(on: date))
    }

    private func page(_ items: [PlanItem], query: String = "") throws -> OmniTodayIndex.Page {
        try OmniTodayIndex.Personal(items: items, catalog: nil, enabled: false,
                                    preferences: .init(), origin: nil).page(now: now, filter: .init(query: query))
    }

    private var seconds: Int { Sample.spent * PlanWorkPolicy.secondsPerMinute }

    @Test("两段、今日截止和跨日实耗命中同一任务只计一次，完成归当日，状态页签不改摘要")
    func overview() throws {
        var lesson = PlanItem(title: Sample.workshop, due: today, estimatedMinutes: Sample.estimate)
        try lesson.setScheduleParts([.init(day: today, clock: Sample.early, minutes: Sample.period),
                                     .init(day: today, clock: Sample.late, minutes: Sample.period)])
        let span = PlanWorkSpan(start: today.addingTimeInterval(-TimeInterval(seconds)),
                                end: today.addingTimeInterval(TimeInterval(seconds)))
        try lesson.recordWork(.init(kind: .manual, spans: [span]))
        let report = PlanItem(title: Sample.report, status: .done, completed: today)
        let late = PlanItem(title: Sample.work, due: span.start)
        let all = [lesson, report, late]
        let result = try page(all)
        let value = TodayOverviewTotals(page: result)
        #expect(value.completed == Sample.single)
        #expect(value.pending == Sample.pair)
        #expect(value.overdue == Sample.single)
        #expect(value.seconds == seconds)
        #expect(lesson.actualSeconds == Sample.pair * seconds)
        #expect(value.pending == OmniTodayScope.pending.count(in: result))
        #expect(value.completed == OmniTodayScope.completed.count(in: result))
        let search = TodayOverviewTotals(page: try page(all, query: Sample.workshop))
        #expect(search.completed == .zero && search.overdue == .zero && search.pending == Sample.single)
        #expect(search.seconds == seconds)
        let none = TodayOverviewTotals(page: try page(all, query: Sample.absent))
        #expect(none.pending == .zero && none.completed == .zero && none.seconds == .zero)
    }

    @Test("保存进展后可给今天只排日期的任务定时，保留估时与实耗，拒绝覆盖已定时间")
    func timeToday() throws {
        let original = PlanItem(title: Sample.workshop, planned: today, estimatedMinutes: Sample.period)
        let session = PlanWorkSession(kind: .manual, spans: [
            .init(start: now.addingTimeInterval(-TimeInterval(seconds)), end: now)
        ])
        var item = try PlanProgressRequest(item: original, version: UUID()).applying(
            summary: Sample.note, next: Sample.next, session: session, editing: nil, now: now)
        func input(_ task: PlanItem) -> SmartBatchInput {
            SmartBatchInput(source: .todaySession, day: now, version: UUID(), omniEnabled: false,
                            items: [task], now: now)
        }
        let snapshot = input(item)
        var draft = SmartBatchPanelDraft(input: snapshot)
        let request = try draft.request(for: snapshot)
        #expect(request.minutes == [item.id: Sample.period - Sample.spent])
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        func preview() throws -> SmartBatchPlan {
            try SmartBatchPlan(request: request, now: now, feed: .init(status: .off), enabled: false,
                               readable: false, items: [item], catalog: nil, preferences: .init(),
                               dependencies: [], archive: .init(home: home))
        }
        let results = try preview().updates(refreshed: preview(), now: now)
        let timed = try #require(results.first)
        #expect(results.count == Sample.single && timed.reviewIdentity == item.reviewIdentity)
        #expect(timed.scheduledPartMinutes == Sample.period - Sample.spent)
        #expect(timed.workLog == item.workLog && timed.progressLog == item.progressLog)
        #expect(timed.estimatedMinutes == original.estimatedMinutes)
        #expect(input(timed).exclusion(timed) != nil)
        draft.durations[item.id] = String(Sample.period)
        #expect(throws: (any Error).self) { try draft.request(for: snapshot) }
        item.plannedClock = Sample.late
        #expect(input(item).exclusion(item) != nil)
        item.plannedClock = nil
        item.planned = PlanPolicy.calendar.date(byAdding: .day, value: Sample.single, to: today)
        #expect(input(item).exclusion(item) != nil)
    }

    @Test("昨日完成的任务补录今日用时，投入跟着实际时段，完成数和列表仍按完成日")
    func effortOutsideCompletionDay() throws {
        let yesterday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -Sample.single, to: today))
        let task = PlanItem(title: Sample.report, status: .done, completed: yesterday)
        let session = PlanWorkSession(kind: .manual, spans: [
            .init(start: now.addingTimeInterval(-TimeInterval(seconds)), end: now)
        ])
        let logged = try PlanProgressRequest(item: task, version: UUID()).applying(
            summary: Sample.note, next: Sample.next, session: session, editing: nil, now: now)
        let result = TodayOverviewTotals(page: try page([logged]))
        #expect(result.seconds == seconds && result.completed == .zero && result.pending == .zero)
        #expect(TodayOverviewTotals(page: try page([logged], query: Sample.absent)).seconds == .zero)
        let closing = try DayRoutineModel.eveningSummary(in: [logged], today: today, catalog: nil,
            preferences: .init(), filter: .init(scope: .day, focus: today), dependencies: [])
        #expect(closing.effortSeconds[task.id] == result.seconds)
    }

    @Test("文字和实耗同时提交时，继续上次保留该笔实际用时")
    func simultaneousProgress() throws {
        let task = PlanItem(title: Sample.workshop)
        let session = PlanWorkSession(kind: .manual, spans: [
            .init(start: now.addingTimeInterval(-TimeInterval(seconds)), end: now)
        ])
        let item = try PlanProgressRequest(item: task, version: UUID()).applying(
            summary: Sample.note, next: Sample.next, session: session, editing: nil, now: now)
        let result = try #require(try PlanResume.latest(in: [item], preferences: .init(), filter: .init(),
                                                        omniEnabled: false, now: now))
        #expect(result.endedAt == now && result.lastSeconds == seconds && result.totalSeconds == seconds)
        #expect(result.item.latestProgress?.sessionID == session.id)
        #expect(TodayOverviewTotals(page: try page([item])).seconds == seconds)
    }

    @Test("纯文字进展可以接着做，早先补录不覆盖下一步，筛选到其他项目时不泄露")
    func resumeProgress() throws {
        let study = PlanItem(title: Sample.workshop, planned: today)
        let request = PlanProgressRequest(item: study, version: UUID())
        var lesson = try request.applying(summary: Sample.note, next: Sample.next, session: nil, editing: nil, now: now)
        #expect(lesson.workLog == nil && lesson.actualSeconds == .zero && lesson.planned == study.planned)
        #expect(ProgressEntryUI.hint(lesson)?.contains(Sample.next) == true)
        #expect(ProgressEntryUI.label(lesson) == ProgressEntryUI.resume)
        let end = now.addingTimeInterval(-TimeInterval(seconds))
        let prior = PlanWorkSpan(start: today, end: today.addingTimeInterval(TimeInterval(seconds)))
        let session = PlanWorkSession(kind: .manual, spans: [prior])
        lesson = try PlanProgressRequest(item: lesson, version: UUID()).applying(
            summary: Sample.absent, next: "", session: session, editing: nil, now: now)
        var work = PlanItem(title: Sample.work, project: try .local(Sample.work))
        try work.recordWork(.init(kind: .manual, spans: [.init(start: end.addingTimeInterval(-TimeInterval(seconds)), end: end)]))
        let list = [lesson, work]
        let resume = try #require(try PlanResume.latest(in: list, preferences: .init(), filter: .init(),
                                                       omniEnabled: false, now: now))
        #expect(resume.item.id == lesson.id && resume.item.latestProgress?.next == Sample.next)
        #expect(resume.lastSeconds == .zero && resume.totalSeconds == seconds)
        let project = try #require(work.project)
        let selected = PlanFilter(selected: [project.id])
        let other = try PlanResume.latest(in: list, preferences: .init(group: .project),
                                          filter: selected, omniEnabled: false, now: now)
        #expect(other?.item == work && other?.lastSeconds == seconds)
    }
}
