import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
struct PlanWorkLogViewTests {
    private enum Fixture {
        static let midnight = PlanPolicy.calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        static let minute = TimeInterval(FocusTimerMath.secondsPerMinute)
        static let block = PlanCapacitySettings.defaultBlock * FocusTimerMath.secondsPerMinute
        static let singleSpan = 1
        static let fractionalSeconds: TimeInterval = 17.5
        static let now = midnight.addingTimeInterval(minute + fractionalSeconds)
        static let name = "整理读书笔记"
        static let legacyMinutes = 15
        static let legacySeconds = legacyMinutes * FocusTimerMath.secondsPerMinute
        static let invalidDates = [
            PlanPolicy.earliest.addingTimeInterval(-minute),
            PlanPolicy.latest.addingTimeInterval(minute),
            Date(timeIntervalSinceReferenceDate: .nan),
            Date(timeIntervalSinceReferenceDate: .infinity)
        ]
    }

    @Test("默认补录按分钟对齐，跨午夜保留一条连续时段，重复提交沿用同一标识")
    func defaultSession() throws {
        let draft = PlanWorkLogViewDraft(now: Fixture.now)
        let end = Fixture.midnight.addingTimeInterval(Fixture.minute)
        #expect(draft.end == end)
        #expect(draft.start == end.addingTimeInterval(-TimeInterval(Fixture.block)))
        let session = try draft.session(now: Fixture.now)
        #expect(session.kind == .manual)
        #expect(session.seconds == Fixture.block)
        #expect(session.undatedSeconds == .zero)
        #expect(session.spans.count == Fixture.singleSpan)
        let span = try #require(session.spans.first)
        #expect(span.start == draft.start && span.end == draft.end)
        let retry = try draft.session(now: Fixture.now.addingTimeInterval(Fixture.minute))
        #expect(retry.id == session.id)
        let another = try PlanWorkLogViewDraft(now: Fixture.now).session(now: Fixture.now)
        #expect(another.id != session.id)
    }

    @Test("补录按可见分钟计算，同一分钟内的隐藏秒数不能产生工时")
    func displayedMinutes() throws {
        var draft = PlanWorkLogViewDraft(now: Fixture.now)
        draft.start = Fixture.midnight.addingTimeInterval(-Fixture.minute + Fixture.fractionalSeconds)
        draft.end = Fixture.midnight
        let session = try draft.session(now: Fixture.now)
        let span = try #require(session.spans.first)
        #expect(span.start == Fixture.midnight.addingTimeInterval(-Fixture.minute))
        #expect(session.seconds == FocusTimerMath.secondsPerMinute)
        draft.start = Fixture.midnight
        draft.end = Fixture.midnight.addingTimeInterval(Fixture.fractionalSeconds)
        #expect(throws: Problem.self) { try draft.session(now: Fixture.now) }
    }

    @Test("空区间、逆序和未来补录均拒绝，失败后保留输入，修正时沿用原标识")
    func rejectedInputRetainsDraft() throws {
        var draft = PlanWorkLogViewDraft(now: Fixture.now)
        let initial = try draft.session(now: Fixture.now)
        let start = draft.start
        let end = draft.end
        for invalidEnd in [start, start.addingTimeInterval(-Fixture.minute), end.addingTimeInterval(Fixture.minute)] {
            draft.end = invalidEnd
            #expect(throws: Problem.self) { try draft.session(now: Fixture.now) }
            #expect(draft.start == start && draft.end == invalidEnd)
        }
        draft.end = end
        let corrected = try draft.session(now: Fixture.now)
        #expect(corrected.id == initial.id)
    }

    @Test("日期越界和非有限时刻在转换为日历分钟之前拒绝")
    func invalidDates() {
        for invalid in Fixture.invalidDates {
            var draft = PlanWorkLogViewDraft(now: Fixture.now)
            draft.start = invalid
            #expect(throws: Problem.self) { try draft.session(now: Fixture.now) }
            draft.start = Fixture.midnight
            draft.end = invalid
            #expect(throws: Problem.self) { try draft.session(now: Fixture.now) }
        }
    }

    @Test("补录时长允许恰好达到总上限，超出上限一分钟则拒绝")
    func durationBound() throws {
        var draft = PlanWorkLogViewDraft(now: Fixture.now)
        draft.start = draft.end.addingTimeInterval(-TimeInterval(PlanWorkPolicy.maxSeconds))
        let session = try draft.session(now: Fixture.now)
        #expect(session.seconds == PlanWorkPolicy.maxSeconds)
        draft.start = draft.start.addingTimeInterval(-Fixture.minute)
        #expect(throws: Problem.self) { try draft.session(now: Fixture.now) }
    }

    @Test("旧累计只显示原有分钟，补录后不把兼容总分钟再次列入历史")
    func legacySummary() throws {
        var item = PlanItem(title: Fixture.name)
        #expect(PlanWorkLogViewDraft.legacySeconds(for: item) == .zero)
        item.actualMinutes = Fixture.legacyMinutes
        #expect(PlanWorkLogViewDraft.legacySeconds(for: item) == Fixture.legacySeconds)
        let session = try PlanWorkLogViewDraft(now: Fixture.now).session(now: Fixture.now)
        try item.recordWork(session)
        let restored = PlanWorkSession(kind: .focus, spans: [], undatedSeconds: FocusTimerMath.secondsPerMinute)
        try item.recordWork(restored)
        #expect(item.actualSeconds == Fixture.legacySeconds + session.seconds + restored.seconds)
        #expect(PlanWorkLogViewDraft.legacySeconds(for: item) == Fixture.legacySeconds)
    }
}
