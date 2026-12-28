import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划中心实际用时、重复计时与日期归属")
struct PlanWorkLogTests {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let minute = FocusTimerMath.secondsPerMinute

    private func span(_ start: TimeInterval, _ end: TimeInterval) -> PlanWorkSpan {
        PlanWorkSpan(start: base.addingTimeInterval(start), end: base.addingTimeInterval(end))
    }

    @Test("旧累计只迁入一次，旧专注草稿不归入某一天，重放与撤销保持原任务")
    func legacyAndReplay() throws {
        let original = PlanItem(title: "整理笔记", estimatedMinutes: 45, actualMinutes: 12)
        let encoded = try JSONEncoder().encode(original)
        var item = try JSONDecoder().decode(PlanItem.self, from: encoded)
        let legacy = 12 * minute
        #expect(item.actualSeconds == legacy)
        let recovered = PlanWorkSession(kind: .focus, spans: [], undatedSeconds: 19)
        let manual = PlanWorkSession(kind: .manual, spans: [span(0, 41)])
        try item.recordWork(recovered)
        try item.recordWork(manual)
        let recorded = item
        let data = try JSONEncoder().encode(item)
        item = try JSONDecoder().decode(PlanItem.self, from: data)
        try item.validateWorkLog()
        try item.recordWork(recovered)
        #expect(item == recorded)
        let log = try #require(item.workLog)
        #expect(log.legacyMinutes == original.actualMinutes)
        #expect(log.undatedSeconds == legacy + recovered.seconds)
        #expect(log.seconds(in: DateInterval(start: base, duration: 3600)) == manual.seconds)
        #expect(log.totalSeconds == legacy + minute)
        #expect(item.actualSeconds == log.totalSeconds)
        #expect(item.actualMinutes == 13)
        try item.removeWork(recovered.id)
        #expect(item.actualSeconds == legacy + manual.seconds)
        #expect(item.actualMinutes == original.actualMinutes)
        try item.removeWork(manual.id)
        #expect(item == original)
        #expect(throws: Problem.self) { try item.removeWork(manual.id) }
        #expect(item == original)
    }

    @Test("旧草稿恢复后继续计时，只有恢复后的时段进入当天统计")
    func resumedLegacyFocus() throws {
        let session = PlanWorkSession(kind: .focus, spans: [span(0, 20), span(30, 55)], undatedSeconds: 15)
        var item = PlanItem(title: "读书")
        try item.recordWork(session)
        let log = try #require(item.workLog)
        #expect(log.undatedSeconds == 15)
        #expect(log.seconds(in: DateInterval(start: base, duration: TimeInterval(minute))) == 45)
        #expect(log.totalSeconds == minute)
        #expect(item.actualMinutes == 1)
    }

    @Test("专注暂停空档可补录，累计秒数跨会话折算整分，撤销后保留不足一分钟的明细")
    func subMinuteAndPauses() throws {
        var item = PlanItem(title: "练习")
        let focus = PlanWorkSession(kind: .focus, spans: [span(0, 20), span(80, 119)])
        let supplement = PlanWorkSession(kind: .manual, spans: [span(79, 80)])
        try item.recordWork(focus)
        #expect(item.actualMinutes == nil)
        #expect(item.actualSeconds == minute - 1)
        try item.recordWork(supplement)
        #expect(item.actualMinutes == 1)
        let log = try #require(item.workLog)
        #expect(log.seconds(in: DateInterval(start: base.addingTimeInterval(20), duration: 59)) == 0)
        #expect(log.seconds(in: DateInterval(start: base, duration: 119)) == minute)
        try item.removeWork(supplement.id)
        #expect(item.actualMinutes == nil)
        #expect(item.actualSeconds == focus.seconds)
        try item.removeWork(focus.id)
        #expect(item.workLog == nil)
        #expect(item.actualSeconds == 0)
    }

    @Test("同标识改内容、不同标识重复补录和一秒重叠均拒绝，原任务不变")
    func conflictingWritesAreAtomic() throws {
        var item = PlanItem(title: "复习")
        let focus = PlanWorkSession(kind: .focus, spans: [span(20, 80)])
        try item.recordWork(focus)
        let original = item
        let conflicts = [
            PlanWorkSession(id: focus.id, kind: .focus, spans: [span(80, 90)]),
            PlanWorkSession(kind: .manual, spans: focus.spans),
            PlanWorkSession(kind: .manual, spans: [span(79, 90)]),
            PlanWorkSession(kind: .focus, spans: [span(0, 10), span(19, 21)])
        ]
        for conflict in conflicts {
            #expect(throws: Problem.self) { try item.recordWork(conflict) }
            #expect(item == original)
        }
    }

    @Test("全库跨来源按真实时段互斥，允许首尾相接，标识相同但时段分离也拒绝")
    func crossTaskConflicts() throws {
        var local = PlanItem(title: "学习")
        let focus = PlanWorkSession(kind: .focus, spans: [span(0, 15), span(45, 60)])
        try local.recordWork(focus)
        let remote = PlanItem(title: "工作", origin: .omniFocus, remoteID: "remote_1")
        var adjacent = remote
        try adjacent.recordWork(.init(kind: .manual, spans: [span(15, 45)]))
        try PlanWorkLog.validate([adjacent, local])
        var overlapping = remote
        try overlapping.recordWork(.init(kind: .manual, spans: [span(15, 46)]))
        #expect(throws: Problem.self) { try PlanWorkLog.validate([local, overlapping]) }
        var reusedID = remote
        try reusedID.recordWork(.init(id: focus.id, kind: .focus, spans: [span(60, 80)]))
        #expect(throws: Problem.self) { try PlanWorkLog.validate([reusedID, local]) }
    }

    @Test("按当地午夜拆分跨日记录，春季跳时与秋季回拨分别按 23 小时和 25 小时计")
    func daylightSavingDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        for (month, day, hours) in [(3, 8, 23), (11, 1, 25)] {
            let date = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day)))
            let civilDay = try #require(calendar.dateInterval(of: .day, for: date))
            let start = civilDay.start.addingTimeInterval(-15)
            let end = civilDay.end.addingTimeInterval(27)
            let session = PlanWorkSession(kind: .focus, spans: [.init(start: start, end: end)])
            var item = PlanItem(title: "跨日计时")
            try item.recordWork(session)
            let log = try #require(item.workLog)
            let before = log.seconds(in: DateInterval(start: start, end: civilDay.start))
            let after = log.seconds(in: DateInterval(start: civilDay.end, end: end))
            #expect(before == 15)
            #expect(log.seconds(in: civilDay) == hours * 3600)
            #expect(after == 27)
            #expect(before + log.seconds(in: civilDay) + after == item.actualSeconds)
        }
    }

    @Test("含毫秒的专注起点在整秒边界拆分，左右相加不丢秒也不重复")
    func fractionalStart() throws {
        let session = PlanWorkSession(kind: .focus, spans: [span(-10.25, 12.75)])
        var item = PlanItem(title: "阅读")
        try item.recordWork(session)
        let log = try #require(item.workLog)
        let left = log.seconds(in: DateInterval(start: base.addingTimeInterval(-20), end: base))
        let right = log.seconds(in: DateInterval(start: base, duration: 20))
        #expect(left + right == 23)
        #expect(log.seconds(in: DateInterval(start: base, duration: 0)) == 0)
    }

    @Test("专注暂停前的半秒结转到下一段，暂停的 15 秒不计入实际时间")
    func fractionalFocusCarry() throws {
        let session = PlanWorkSession(kind: .focus, spans: [span(0, 30.5), span(45.5, 75)])
        var item = PlanItem(title: "分段阅读")
        try item.recordWork(session)
        let log = try #require(item.workLog)
        #expect(session.seconds == minute)
        #expect(item.actualSeconds == minute)
        #expect(item.actualMinutes == 1)
        #expect(log.seconds(in: DateInterval(start: base, duration: 30.5)) == 30)
        #expect(log.seconds(in: DateInterval(start: base.addingTimeInterval(30.5), duration: 15)) == 0)
        #expect(log.seconds(in: DateInterval(start: base.addingTimeInterval(45.5), duration: 29.5)) == 30)
    }

    @Test("毫秒边界跨暂停保留进位，单次会话至少一秒")
    func millisecondPrecision() throws {
        let first = span(0, 0.999), second = span(30, 30.001)
        #expect(first.milliseconds + second.milliseconds == PlanWorkPolicy.millisecondsPerSecond)
        #expect(throws: Problem.self) { try PlanWorkSession(kind: .focus, spans: [first]).validate() }
        var item = PlanItem(title: "分段阅读")
        try item.recordWork(.init(kind: .focus, spans: [first, second]))
        let log = try #require(item.workLog)
        #expect(log.totalSeconds == 1)
        #expect(log.seconds(in: DateInterval(start: first.start, end: first.end)) == 0)
        #expect(log.seconds(in: DateInterval(start: second.start, end: second.end)) == 1)
        #expect(item.actualMinutes == nil)
    }

    @Test("秒级显示保留已有整分与整小时格式")
    func durationLabels() {
        #expect(PlanWorkFormat.duration(.min) == PlanTimeModel.formatMinutes(.zero))
        #expect(PlanWorkFormat.duration(35) == "35s")
        #expect(PlanWorkFormat.duration(minute + 8) == "1m8s")
        #expect(PlanWorkFormat.duration(90 * minute) == PlanTimeModel.formatMinutes(90))
        #expect(PlanWorkFormat.duration(90 * minute + 2) == "1h30m2s")
    }

    @Test("任务用时包含旧值，恰到分钟上限可保存，超出一秒不会按截断后的分钟放行")
    func secondsLimit() throws {
        let maximum = PlanCapacitySettings.actualMinutesRange.upperBound
        var item = PlanItem(title: "长期项目", actualMinutes: maximum - 1)
        try item.recordWork(.init(kind: .manual, spans: [span(0, TimeInterval(minute))]))
        #expect(item.actualSeconds == PlanWorkPolicy.maxSeconds)
        #expect(item.actualMinutes == maximum)
        let original = item
        #expect(throws: Problem.self) { try item.recordWork(.init(kind: .focus, spans: [span(-1, 0)])) }
        #expect(item == original)
    }

    @Test("拒绝空记录、无日期补录、非法秒数、异常日期、倒序和重叠时段")
    func invalidSessions() {
        let invalid: [PlanWorkSession] = [
            .init(kind: .focus, spans: []),
            .init(kind: .manual, spans: [], undatedSeconds: 1),
            .init(kind: .manual, spans: [span(0, 1)], undatedSeconds: 1),
            .init(kind: .focus, spans: [span(0, 1)], undatedSeconds: -1),
            .init(kind: .focus, spans: [span(0, 1)], undatedSeconds: .max),
            .init(kind: .focus, spans: [span(0, 0)]),
            .init(kind: .focus, spans: [span(10, 9)]),
            .init(kind: .manual, spans: [span(0, 1.5)]),
            .init(kind: .focus, spans: [span(0, .infinity)]),
            .init(kind: .focus, spans: [span(.nan, 0)]),
            .init(kind: .focus, spans: [span(30, 60), span(0, 15)]),
            .init(kind: .focus, spans: [span(0, 60), span(59, 80)])
        ]
        for session in invalid {
            #expect(throws: Problem.self) { try session.validate() }
        }
    }

    @Test("每次专注的时段数和每个任务的会话数不能越界")
    func collectionBounds() throws {
        let spans = (0...PlanWorkPolicy.maxSpansPerSession).map { span(TimeInterval($0), TimeInterval($0 + 1)) }
        try PlanWorkSession(kind: .focus, spans: Array(spans.dropLast())).validate()
        let session = PlanWorkSession(kind: .focus, spans: spans)
        #expect(throws: Problem.self) { try session.validate() }
        let data = try JSONEncoder().encode(session)
        #expect(throws: Problem.self) { try JSONDecoder().decode(PlanWorkSession.self, from: data) }
        let sessions = (0...PlanWorkPolicy.maxSessionsPerItem).map { _ in
            PlanWorkSession(kind: .focus, spans: [], undatedSeconds: 1)
        }
        var item = PlanItem(title: "会话数量", actualMinutes: sessions.count / minute)
        item.workLog = PlanWorkLog(sessions: sessions)
        #expect(throws: Problem.self) { try item.validateWorkLog() }
        let oversized = try JSONEncoder().encode(item)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(PlanItem.self, from: oversized) }
    }

    @Test("拒绝不一致的兼容总数、重复会话、畸形旧累计和未知来源枚举")
    func archiveIntegrity() throws {
        let session = PlanWorkSession(kind: .manual, spans: [span(0, 60)])
        var item = PlanItem(title: "记录校验", actualMinutes: 2)
        item.workLog = PlanWorkLog(sessions: [session])
        #expect(throws: Problem.self) { try item.validateWorkLog() }
        item.workLog = PlanWorkLog(sessions: [session, session])
        #expect(throws: Problem.self) { try item.validateWorkLog() }
        for invalid in [-1, Int.max] {
            item.workLog = PlanWorkLog(legacyMinutes: invalid, sessions: [session])
            #expect(throws: Problem.self) { try item.validateWorkLog() }
        }
        let data = try JSONEncoder().encode(session)
        var bad = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        bad["kind"] = "unknown"
        let invalid = try JSONSerialization.data(withJSONObject: bad)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(PlanWorkSession.self, from: invalid) }
    }
}
