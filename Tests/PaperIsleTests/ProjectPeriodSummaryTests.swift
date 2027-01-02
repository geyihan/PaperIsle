import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("项目周期汇总")
struct ProjectPeriodSummaryTests {
    private enum Sample {
        static let title = "示例任务"
        static let childTitle = "示例子任务"
        static let project = PlanFacet(id: "sampleProject", path: [title])
        static let peer = PlanFacet(id: "peerProject", path: [title])
        static let blankProject = PlanFacet(id: "   ", path: [title])
        static let losAngeles = "America/Los_Angeles"
        static let year = 2026
        static let jan = 1
        static let mar = 3
        static let nov = 11
        static let one = 1
        static let two = 2
        static let three = 3
        static let six = 6
        static let nine = 9
        static let ten = 10
        static let lateHour = 23
        static let lateMinute = 45
        static let morningHour = 9
        static let spanBefore = 40
        static let spanAfter = 55
        static let undated = 17
        static let legacyMinutes = 15
        static let maxProjectionSampleCount = 5_000
    }
    private typealias S = Sample

    private let calendar: Calendar
    private let start: Date
    private let end: Date

    init() throws {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = try #require(TimeZone(identifier: S.losAngeles))
        calendar = gregorian
        start = try #require(gregorian.date(from: DateComponents(year: S.year, month: S.jan, day: S.one)))
        end = try #require(gregorian.date(from: DateComponents(year: S.year, month: S.jan, day: S.ten)))
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int = .zero, minute: Int = .zero) throws -> Date {
        try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)))
    }

    private func shift(_ date: Date, days: Int, seconds: Int = .zero) throws -> Date {
        let shifted = try #require(calendar.date(byAdding: .day, value: days, to: date))
        return shifted.addingTimeInterval(TimeInterval(seconds))
    }

    private func addFocusSpan(_ item: inout PlanItem, start: Date, end: Date) throws {
        try item.recordWork(PlanWorkSession(kind: .focus, spans: [.init(start: start, end: end)]))
    }

    @Test("起止边界、单日周期、时间进度与末周截断")
    func boundariesAndTruncation() throws {
        let dayStart = try makeDate(year: S.year, month: S.jan, day: S.one, hour: S.lateHour, minute: S.lateMinute)
        let single = try ProjectPeriodSummary(items: [], start: dayStart, end: start, now: dayStart, calendar: calendar)
        #expect(single.timeFraction == .zero)
        #expect(single.weekCount == S.one)
        #expect(single.weekIndex == S.one)
        #expect(single.weekStart == start)
        #expect(single.weekEnd == start)

        let afterSingle = try shift(start, days: S.one)
        let singleEnded = try ProjectPeriodSummary(items: [], start: start, end: start, now: afterSingle, calendar: calendar)
        #expect(singleEnded.timeFraction == Double(S.one))
        #expect(singleEnded.weekIndex == singleEnded.weekCount)

        let firstWeekEnd = try shift(start, days: PlanPolicy.weekDays - S.one)
        let firstWeekLast = try ProjectPeriodSummary(items: [], start: start, end: end, now: firstWeekEnd, calendar: calendar)
        #expect(firstWeekLast.weekIndex == S.one)
        #expect(firstWeekLast.weekStart == start)
        #expect(firstWeekLast.weekEnd == firstWeekEnd)

        let secondWeekDay = try shift(start, days: PlanPolicy.weekDays)
        let secondWeek = try ProjectPeriodSummary(items: [], start: start, end: end, now: secondWeekDay, calendar: calendar)
        #expect(secondWeek.weekCount == S.two)
        #expect(secondWeek.weekIndex == S.two)
        #expect(secondWeek.weekStart == secondWeekDay)
        #expect(secondWeek.weekEnd == end)
        #expect(abs(secondWeek.timeFraction - Double(PlanPolicy.weekDays) / Double(S.ten)) < 1e-9)

        let onEnd = try ProjectPeriodSummary(items: [], start: start, end: end, now: end, calendar: calendar)
        #expect(onEnd.weekIndex == S.two)
        #expect(abs(onEnd.timeFraction - Double(S.nine) / Double(S.ten)) < 1e-9)
    }

    @Test("跨夏令时春令与秋令保持自然日与跨日工时拆分")
    func daylightSavingTransitions() throws {
        let springStart = try makeDate(year: S.year, month: S.mar, day: S.six)
        let springNow = try shift(springStart, days: S.three)
        let springEnd = try shift(springStart, days: PlanPolicy.weekDays + S.two)
        var springItem = PlanItem(title: S.title, status: .doing, project: S.project)
        let springMidnight = try makeDate(year: S.year, month: S.mar, day: S.six + S.two)
        try addFocusSpan(
            &springItem,
            start: springMidnight.addingTimeInterval(-TimeInterval(S.spanBefore)),
            end: springMidnight.addingTimeInterval(TimeInterval(S.spanAfter))
        )

        let springSummary = try ProjectPeriodSummary(
            items: [springItem],
            start: springStart,
            end: springEnd,
            now: springNow,
            calendar: calendar
        )
        #expect(springSummary.weekCount == S.two)
        #expect(springSummary.weekIndex == S.one)
        #expect(abs(springSummary.timeFraction - Double(S.three) / Double(PlanPolicy.weekDays + S.three)) < 1e-9)
        #expect(springSummary.weekSeconds == S.spanBefore + S.spanAfter)
        #expect(springSummary.periodSeconds == S.spanBefore + S.spanAfter)

        let fallStart = try makeDate(year: S.year, month: S.nov, day: S.one)
        let fallEnd = try shift(fallStart, days: S.one)
        let fallAfter = try shift(fallEnd, days: S.one)
        let fallSummary = try ProjectPeriodSummary(
            items: [],
            start: fallStart,
            end: fallEnd,
            now: fallAfter,
            calendar: calendar
        )
        #expect(fallSummary.weekStart == fallStart)
        #expect(fallSummary.weekEnd == fallEnd)
        #expect(fallSummary.weekIndex == fallSummary.weekCount)
        #expect(fallSummary.timeFraction == Double(S.one))
    }

    @Test("未开始与已结束状态规则")
    func notStartedAndEnded() throws {
        let doneInPeriod = PlanItem(title: S.title, status: .done, completed: start, project: S.project)
        var worked = PlanItem(title: S.childTitle, status: .doing, project: S.project)
        try addFocusSpan(&worked, start: start, end: start.addingTimeInterval(TimeInterval(S.spanAfter)))

        let beforeStart = try shift(start, days: -S.one)
        let notStarted = try ProjectPeriodSummary(
            items: [doneInPeriod, worked],
            start: start,
            end: end,
            now: beforeStart,
            calendar: calendar
        )
        #expect(notStarted.timeFraction == .zero)
        #expect(notStarted.weekIndex == .zero)
        let expectedWeekOneEnd = try shift(start, days: PlanPolicy.weekDays - S.one)
        #expect(notStarted.weekStart == start)
        #expect(notStarted.weekEnd == expectedWeekOneEnd)
        #expect(notStarted.weekCompleted == .zero)
        #expect(notStarted.weekSeconds == .zero)
        #expect(notStarted.periodCompleted == .zero)
        #expect(notStarted.periodSeconds == .zero)
        #expect(notStarted.projectedFinish == nil)

        let afterEnd = try shift(end, days: S.two)
        let ended = try ProjectPeriodSummary(
            items: [doneInPeriod, worked],
            start: start,
            end: end,
            now: afterEnd,
            calendar: calendar
        )
        #expect(ended.timeFraction == Double(S.one))
        let expectedWeekTwoStart = try shift(start, days: PlanPolicy.weekDays)
        #expect(ended.weekIndex == ended.weekCount)
        #expect(ended.weekStart == expectedWeekTwoStart)
        #expect(ended.weekEnd == end)
        #expect(ended.weekCompleted == .zero)
        #expect(ended.weekSeconds == .zero)
        #expect(ended.periodCompleted == S.one)
        #expect(ended.periodSeconds == S.spanAfter)
        #expect(ended.projectedFinish == nil)
    }

    @Test("跨周任务完成时间边界、未来排除与工时截断")
    func completionWindowAndWorkLogTruncation() throws {
        let week2Start = try shift(start, days: PlanPolicy.weekDays)
        let now = try shift(week2Start, days: .zero, seconds: S.spanBefore)

        let week1Done = PlanItem(title: S.title, status: .done, completed: start, project: S.project)
        let week2DoneNow = PlanItem(title: S.title, status: .done, completed: now, project: S.project)
        let futureDone = PlanItem(
            title: S.title,
            status: .done,
            completed: now.addingTimeInterval(TimeInterval(S.one)),
            project: S.project
        )
        let afterEndDone = PlanItem(
            title: S.title,
            status: .done,
            completed: try shift(end, days: S.one),
            project: S.project
        )

        var crossWeekWork = PlanItem(title: S.title, status: .doing, project: S.project, actualMinutes: S.legacyMinutes)
        try addFocusSpan(
            &crossWeekWork,
            start: week2Start.addingTimeInterval(-TimeInterval(S.spanAfter)),
            end: week2Start.addingTimeInterval(TimeInterval(S.spanAfter))
        )
        try crossWeekWork.recordWork(.init(kind: .focus, spans: [], undatedSeconds: S.undated))

        let summary = try ProjectPeriodSummary(
            items: [week1Done, week2DoneNow, futureDone, afterEndDone, crossWeekWork],
            start: start,
            end: end,
            now: now,
            calendar: calendar
        )
        #expect(summary.total == 5)
        #expect(summary.finished == 4)
        #expect(summary.remaining == S.one)
        #expect(summary.weekCompleted == S.one)
        #expect(summary.periodCompleted == S.two)
        #expect(summary.weekSeconds == S.spanBefore)
        #expect(summary.periodSeconds == S.spanAfter + S.spanBefore)

        let emptyRange = try ProjectPeriodSummary(
            items: [crossWeekWork],
            start: start,
            end: end,
            now: start,
            calendar: calendar
        )
        #expect(emptyRange.weekSeconds == .zero)
        #expect(emptyRange.periodSeconds == .zero)
    }

    @Test("去重、父子各算一项、取消失联排除与关联文档去重")
    func deduplicationHierarchyCancellationAndDocuments() throws {
        let docA = EntryKey(library: UUID(), document: UUID())
        let docB = EntryKey(library: UUID(), document: UUID())

        var parent = PlanItem(title: S.title, status: .done, completed: start)
        parent.key = docA
        var duplicateParent = parent
        duplicateParent.title = S.childTitle

        var child = PlanItem(title: S.childTitle, status: .todo)
        child.localParentID = parent.id
        child.key = docA

        var secondDoc = PlanItem(title: S.title, status: .todo)
        secondDoc.key = docB

        var cancelled = PlanItem(title: S.title, status: .cancelled, actualMinutes: S.legacyMinutes)
        cancelled.key = EntryKey(library: UUID(), document: UUID())

        var missing = PlanItem(title: S.title, origin: .omniFocus, remoteID: S.title, missing: true)
        missing.key = EntryKey(library: UUID(), document: UUID())

        let summary = try ProjectPeriodSummary(
            items: [parent, duplicateParent, child, secondDoc, cancelled, missing],
            start: start,
            end: end,
            now: try shift(start, days: S.one),
            calendar: calendar
        )
        #expect(summary.total == S.three)
        #expect(summary.finished == S.one)
        #expect(summary.remaining == S.two)
        #expect(abs(summary.taskFraction - Double(S.one) / Double(S.three)) < 1e-9)
        #expect(summary.documentCount == S.two)
    }

    @Test("预计完成日期与空数据")
    func projectionAndEmptyData() throws {
        let done1 = PlanItem(title: S.title, status: .done, completed: start, project: S.project)
        let done2 = PlanItem(title: S.title, status: .done, completed: try shift(start, days: S.one), project: S.project)
        let todo1 = PlanItem(title: S.title, status: .todo, project: S.project)
        let todo2 = PlanItem(title: S.title, status: .doing, project: S.project)

        let dayOne = try ProjectPeriodSummary(
            items: [done1, done2, todo1, todo2],
            start: start,
            end: end,
            now: try makeDate(year: S.year, month: S.jan, day: S.one, hour: S.morningHour),
            calendar: calendar
        )
        #expect(dayOne.projectedFinish == nil)

        let dayTwoOneSample = try ProjectPeriodSummary(
            items: [done1, todo1, todo2],
            start: start,
            end: end,
            now: try shift(start, days: S.one),
            calendar: calendar
        )
        #expect(dayTwoOneSample.projectedFinish == nil)

        let dayThree = try ProjectPeriodSummary(
            items: [done1, done2, todo1, todo2],
            start: start,
            end: end,
            now: try shift(start, days: S.two),
            calendar: calendar
        )
        let expectedFinish = try shift(start, days: S.two + S.three)
        #expect(dayThree.projectedFinish == expectedFinish)

        let allDone = try ProjectPeriodSummary(
            items: [done1, done2],
            start: start,
            end: end,
            now: try shift(start, days: S.two),
            calendar: calendar
        )
        #expect(allDone.projectedFinish == nil)
        #expect(allDone.remaining == .zero)
        #expect(allDone.taskFraction == Double(S.one))

        let empty = try ProjectPeriodSummary(items: [], start: start, end: end, now: start, calendar: calendar)
        #expect(empty.weekIndex == S.one)
        #expect(empty.total == .zero)
        #expect(empty.finished == .zero)
        #expect(empty.remaining == .zero)
        #expect(empty.taskFraction == .zero)
        #expect(empty.documentCount == .zero)
        #expect(empty.projectedFinish == nil)
    }

    @Test("预测超过合法日期范围时返回 nil")
    func projectionOutOfValidRangeReturnsNil() throws {
        let maxPeriodEnd = try shift(start, days: ProjectPeriodArchive.maxDays - S.one)
        let count = min(PlanPolicy.maxItems, S.maxProjectionSampleCount)
        var items: [PlanItem] = [
            PlanItem(title: S.title, status: .done, completed: start, project: S.project),
            PlanItem(title: S.title, status: .done, completed: start, project: S.project)
        ]
        if count > S.two {
            for _ in S.two..<count {
                items.append(PlanItem(title: S.title, status: .todo, project: S.project))
            }
        }
        let summary = try ProjectPeriodSummary(
            items: items,
            start: start,
            end: maxPeriodEnd,
            now: maxPeriodEnd,
            calendar: calendar
        )
        #expect(summary.remaining == count - S.two)
        #expect(summary.projectedFinish == nil)
    }

    @Test("非法输入与异常校验")
    func validationErrors() throws {
        let earlier = try shift(start, days: -S.one)
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: [], start: start, end: earlier, now: start, calendar: calendar)
        }

        let nanDate = Date(timeIntervalSinceReferenceDate: .nan)
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: [], start: nanDate, end: end, now: start, calendar: calendar)
        }
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: [], start: start, end: end, now: nanDate, calendar: calendar)
        }
        let nanDone = PlanItem(title: S.title, status: .done, completed: nanDate, project: S.project)
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: [nanDone], start: start, end: end, now: start, calendar: calendar)
        }

        let overMaxEnd = try shift(start, days: ProjectPeriodArchive.maxDays)
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: [], start: start, end: overMaxEnd, now: start, calendar: calendar)
        }

        let tooMany = Array(repeating: PlanItem(title: S.title), count: PlanPolicy.maxItems + S.one)
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: tooMany, start: start, end: end, now: start, calendar: calendar)
        }

        let mixedProjects = [
            PlanItem(title: S.title, project: S.project),
            PlanItem(title: S.childTitle, project: S.peer)
        ]
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: mixedProjects, start: start, end: end, now: start, calendar: calendar)
        }

        let mixedWithNil = [
            PlanItem(title: S.title, project: S.project),
            PlanItem(title: S.childTitle)
        ]
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: mixedWithNil, start: start, end: end, now: start, calendar: calendar)
        }

        let blankProjectItem = [PlanItem(title: S.title, project: S.blankProject)]
        #expect(throws: Problem.self) {
            try ProjectPeriodSummary(items: blankProjectItem, start: start, end: end, now: start, calendar: calendar)
        }

        var overlapA = PlanItem(title: S.title, project: S.project)
        var overlapB = PlanItem(title: S.childTitle, project: S.project)
        try addFocusSpan(&overlapA, start: start, end: start.addingTimeInterval(TimeInterval(S.spanAfter)))
        try addFocusSpan(
            &overlapB,
            start: start.addingTimeInterval(TimeInterval(S.spanBefore)),
            end: start.addingTimeInterval(TimeInterval(S.spanAfter + S.spanBefore))
        )
        #expect(throws: (any Error).self) {
            try ProjectPeriodSummary(items: [overlapA, overlapB], start: start, end: end, now: start, calendar: calendar)
        }
    }

    @Test("任务取消时响应 Task.checkCancellation")
    func cancellation() async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in stream {}
            return try ProjectPeriodSummary(items: [], start: start, end: end, now: start, calendar: calendar)
        }
        task.cancel()
        continuation.finish()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }
}
