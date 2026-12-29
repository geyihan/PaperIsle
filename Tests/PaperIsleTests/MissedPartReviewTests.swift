import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("已过分段的执行确认与原计划留存")
struct MissedPartReviewTests {
    private enum F {
        static let monday = "2026-12-28", task = "分段练习", source = "外部任务"
        static let start = PlanCapacitySettings().workdayStart
        static let end = PlanCapacitySettings().workdayEnd
        static let block = 60, estimate = block + block, spent = 20
        static let seconds = PlanWorkPolicy.secondsPerMinute
        static let second = TimeInterval(1)
        static let oldPart = PlanClock(hour: 7, minute: .zero)
    }

    private let day: Date, night: Date, tomorrow: Date
    private let missed, future: PlanSchedulePart

    init() throws {
        let monday = try WeekPolicy.decode(F.monday)
        let next = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: monday)?.end)
        day = monday
        tomorrow = next
        night = try #require(F.end.exactDate(on: monday))
        missed = .init(day: monday, clock: F.start, minutes: F.block)
        future = .init(day: next, clock: F.start, minutes: F.block, schedulePinned: true)
    }

    private func request(parts: [PlanSchedulePart], recorded: PlanWorkSpan? = nil,
                         clock: Date? = nil, focus: Date? = nil) throws -> MissedPartReview {
        var task = PlanItem(title: F.task, estimatedMinutes: F.estimate)
        try task.setScheduleParts(parts)
        if let recorded { try task.recordWork(.init(kind: .manual, spans: [recorded])) }
        return try MissedPartReview(item: task, partID: missed.id, day: focus ?? day,
                                    version: UUID(), now: clock ?? night)
    }

    @Test("未执行的首段腾出额度，保留后续固定时段，只补缺口")
    func releaseWithoutEffort() throws {
        let review = try request(parts: [missed, future])
        #expect(review.item.remainingPartMinutes == .zero)
        let updated = try review.applying(.skipped, now: night)
        #expect(updated.scheduleParts == [future] && updated.planned == tomorrow)
        #expect(updated.estimatedMinutes == F.estimate && updated.actualSeconds == .zero)
        #expect(updated.latestProgress == nil && updated.status == .todo)
        #expect(updated.progressLog?.entries.first?.reviewedPart == missed)
        let work = try PlanRemainder(item: updated, now: night)
        #expect(work.gapMinutes == F.block && work.futureMinutes == F.block)
        #expect(DayClosingDecision(item: updated, now: night, settings: .init(), catalog: nil) == .reserve(F.block))
    }

    @Test("暂不处理零变化，完成整项任务保留所有分段，不把经过的时间当实耗")
    func noImplicitAction() throws {
        let review = try request(parts: [missed, future])
        #expect(try review.applying(.later, now: night) == review.item)
        let completed = try review.applying(.completed, now: night)
        #expect(completed.status == .done && completed.completed == night)
        #expect(completed.scheduleParts == review.item.scheduleParts && completed.actualSeconds == .zero)
        #expect(completed.progressLog == nil)
    }

    @Test("已录部分执行只复用原始用时，拒绝未执行、重叠及跨段补录")
    func recordedWork() throws {
        let slot = try missed.interval()
        let span = PlanWorkSpan(start: slot.start, end: slot.start.addingTimeInterval(TimeInterval(F.spent * F.seconds)))
        let review = try request(parts: [missed, future], recorded: span)
        let saved = try review.applying(.partial(nil), now: night)
        #expect(saved.workLog == review.item.workLog && saved.actualMinutes == F.spent)
        #expect(saved.latestProgress?.reviewedPart == missed && saved.latestProgress?.sessionID == nil)
        #expect(try PlanRemainder(item: saved, now: night).gapMinutes == F.block - F.spent)
        #expect(throws: Problem.self) { try review.applying(.skipped, now: night) }
        #expect(throws: Problem.self) { try review.applying(.partial(span), now: night) }
        let empty = try request(parts: [missed])
        #expect(throws: Problem.self) { try empty.applying(.partial(nil), now: night) }
        let invalid = [
            PlanWorkSpan(start: slot.start, end: slot.start),
            PlanWorkSpan(start: slot.start, end: slot.end),
            PlanWorkSpan(start: slot.start.addingTimeInterval(-F.second), end: span.end),
            PlanWorkSpan(start: span.end, end: slot.end.addingTimeInterval(F.second))
        ]
        for bad in invalid {
            #expect(throws: Problem.self) { try empty.applying(.partial(bad), now: night) }
        }
    }

    @Test("只移除选中时段，最后一段释放后回到未排期，Markdown 原文不变")
    func onlySelectedReservation() throws {
        let earlier = PlanSchedulePart(day: day, clock: F.oldPart, minutes: F.block, schedulePinned: true)
        let review = try request(parts: [earlier, missed])
        let saved = try review.applying(.skipped, now: night)
        #expect(saved.scheduleParts == [earlier] && saved.plannedClock == F.oldPart)
        var task = PlanItem(title: F.task, origin: .markdown,
                            key: .init(library: UUID(), document: UUID()),
                            markdown: .init(line: PlanArchivePolicy.firstPosition, text: F.task, heading: nil))
        try task.setScheduleParts([missed])
        let single = try MissedPartReview(item: task, partID: missed.id, day: day, version: UUID(), now: night)
        let released = try single.applying(.skipped, now: night)
        #expect(released.scheduleParts == nil && released.planned == nil && released.plannedClock == nil)
        #expect(released.markdown == task.markdown && released.key == task.key)
        #expect(DayClosingDecision(item: released, now: night, settings: .init(), catalog: nil) == .manual)
    }

    @Test("一分钟的分段可按整秒记录实耗，整段已有投入时不再释放")
    func shortSegment() throws {
        var short = missed
        short.minutes = PlanSchedulePart.minutesRange.lowerBound
        let review = try request(parts: [short])
        let slot = review.interval
        let partial = PlanWorkSpan(start: slot.start, end: slot.start.addingTimeInterval(F.second))
        let saved = try review.applying(.partial(partial), now: night)
        #expect(saved.actualSeconds == partial.seconds && saved.actualMinutes == nil)
        #expect(saved.latestProgress?.reviewedPart == short)
        let full = try request(parts: [short], recorded: .init(start: slot.start, end: slot.end))
        #expect(throws: Problem.self) { try full.applying(.partial(nil), now: night) }
        #expect(throws: Problem.self) { try full.applying(.skipped, now: night) }
    }

    @Test("分段采用左闭右开，固定、跨日、来源错误和新时段已开始均拒绝")
    func boundariesAndAccess() throws {
        let end = try missed.interval().end
        #expect(throws: Problem.self) { try request(parts: [missed], clock: end.addingTimeInterval(-F.second)) }
        let elapsed = try request(parts: [missed], clock: end, focus: night)
        #expect(try elapsed.applying(.skipped, now: end).scheduleParts == nil)
        #expect(throws: Problem.self) { try elapsed.applying(.completed, now: tomorrow) }
        #expect(throws: Problem.self) { try request(parts: [missed], focus: tomorrow) }
        var pinned = missed
        pinned.schedulePinned = true
        #expect(throws: Problem.self) { try request(parts: [pinned]) }
        let upcoming = PlanSchedulePart(day: day, clock: F.end, minutes: F.block)
        let before = try request(parts: [missed, upcoming], clock: end)
        #expect(throws: Problem.self) { try request(parts: [missed, upcoming]) }
        #expect(throws: Problem.self) { try before.applying(.skipped, now: night) }
        let external = PlanItem(title: F.task, origin: .omniFocus, remoteID: F.source)
        #expect(throws: Problem.self) {
            try MissedPartReview(item: external, partID: missed.id, day: day, version: UUID(), now: night)
        }
    }
}
