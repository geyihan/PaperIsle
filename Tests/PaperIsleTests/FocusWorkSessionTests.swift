import Foundation
import Testing
@testable import PaperIsle

@Suite("专注时段与实际用时")
@MainActor
struct FocusWorkSessionTests {
    private enum Sample {
        static let midnight = PlanPolicy.calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: .zero))
        static let minute = FocusTimerMath.secondsPerMinute
        static let history = 7
        static let estimate = 45
    }

    @Test("补录必须避开未保存的专注，但能利用暂停间隙")
    func pendingConflicts() {
        let timer = FocusSessionState(item: PlanItem(title: "练习"), returnFilter: .init(scope: .day))
        let first = Sample.midnight
        let minute = TimeInterval(Sample.minute)
        let second = first.addingTimeInterval(minute)
        let third = second.addingTimeInterval(minute)
        let instant = ContinuousClock.now
        timer.start(at: instant, wallTime: first)
        timer.pause(at: instant + .seconds(Sample.minute))
        let other = PlanWorkSession(kind: .manual, spans: [.init(start: first, end: second)])
        let duringBreak = PlanWorkSession(kind: .manual, spans: [.init(start: second, end: third)])
        #expect(timer.conflicts(with: other))
        #expect(!timer.conflicts(with: duringBreak))
        #expect(timer.pendingSeconds == Sample.minute)
    }

    private func isolated(history: Int? = nil, _ run: (URL, PlanStore, PlanItem) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let store = PlanStore(home: home)
        let item = PlanItem(title: "练习", estimatedMinutes: Sample.estimate, actualMinutes: history)
        try store.save(item, replacing: nil)
        let saved = try #require(store.items.first)
        try run(home, store, saved)
    }

    @Test("跨日倒计时按活动区间分日，排除暂停和到点后延迟的刷新")
    func countdownAcrossMidnight() throws {
        try isolated { _, store, item in
            let timer = FocusSessionState(item: item, returnFilter: .init(scope: .day))
            let now = ContinuousClock.now
            let start = Sample.midnight.addingTimeInterval(-45)
            let restart = Sample.midnight.addingTimeInterval(300)
            timer.reset(to: .countdown(minutes: 2))
            timer.start(at: now, wallTime: start)
            timer.pause(at: now + .seconds(60))
            timer.start(at: now + .seconds(345), wallTime: restart)
            timer.advance(to: now + .seconds(600))
            #expect(timer.countdownFinished)
            try timer.save(to: store, recordTime: true)

            let saved = try #require(store.items.first)
            let log = try #require(saved.workLog)
            let record = try #require(log.sessions.first)
            #expect(log.sessions.count == 1 && record.kind == .focus)
            #expect(record.spans == [
                PlanWorkSpan(start: start, end: start.addingTimeInterval(60)),
                PlanWorkSpan(start: restart, end: restart.addingTimeInterval(60))
            ])
            #expect(log.seconds(in: DateInterval(start: start, end: Sample.midnight)) == 45)
            #expect(log.seconds(in: DateInterval(start: Sample.midnight, end: restart.addingTimeInterval(300))) == 75)
            #expect(saved.actualMinutes == 2 && saved.estimatedMinutes == Sample.estimate)
        }
    }

    @Test("恢复草稿后等待休眠确认，计入时按原始时段截到倒计时终点", arguments: [true, false])
    func sleepDecision(include: Bool) throws {
        try isolated { home, store, item in
            let timer = FocusSessionState(item: item, returnFilter: .init(scope: .day))
            let now = ContinuousClock.now
            timer.reset(to: .countdown(minutes: 1))
            timer.start(at: now, wallTime: Sample.midnight)
            timer.prepareForSleep(at: now + .seconds(15))
            timer.finishSleep(at: now + .seconds(135))
            try timer.checkpoint().persist(home: home)
            let value = try #require(try FocusResume.take(home: home))
            let restored = FocusSessionState(resuming: value)
            #expect(throws: (any Error).self) { try restored.save(to: store, recordTime: true) }
            #expect(restored.sleepSeconds == 120 && restored.pendingSeconds == 15)
            #expect(store.items.first?.workLog == nil)
            restored.resolveSleep(include: include)
            restored.resolveSleep(include: !include)
            try restored.save(to: store, recordTime: true)
            let saved = try #require(store.items.first)
            let expected = include ? Sample.minute : 15
            let interval = DateInterval(start: Sample.midnight, duration: TimeInterval(expected))
            #expect(saved.actualSeconds == expected)
            #expect(saved.workLog?.seconds(in: interval) == expected)
        }
    }

    @Test("退出草稿保存后重放，计划归档重载仍只计一次")
    func replayAfterRestart() throws {
        try isolated { home, store, item in
            let timer = FocusSessionState(item: item, returnFilter: .init(scope: .day))
            let now = ContinuousClock.now
            timer.start(at: now, wallTime: Sample.midnight)
            timer.pause(at: now + .seconds(91))
            timer.noteDraft = "已完成第一章"
            try timer.checkpoint().persist(home: home)
            let value = try #require(try FocusResume.take(home: home))
            #expect(try FocusResume.take(home: home) == nil)
            try FocusSessionState(resuming: value).save(to: store, recordTime: true)
            let first = try #require(store.items.first)
            #expect(first.actualSeconds == 91 && first.workLog?.sessions.count == 1)
            #expect(first.note == timer.noteDraft)

            let reopened = PlanStore(home: home)
            let replay = FocusSessionState(resuming: value)
            try replay.save(to: reopened, recordTime: true)
            #expect(!replay.hasPendingDraft)
            #expect(reopened.items.first == first)
        }
    }

    @Test("重启前的半秒与下一段合并，暂停区间原样保留")
    func subsecondCarryAndPause() throws {
        try isolated { home, store, item in
            let timer = FocusSessionState(item: item, returnFilter: .init(scope: .day))
            let now = ContinuousClock.now
            timer.reset(to: .countdown(minutes: 1))
            timer.start(at: now, wallTime: Sample.midnight)
            timer.advance(to: now + .milliseconds(12_333))
            timer.pause(at: now + .milliseconds(30_500))
            try timer.checkpoint().persist(home: home)
            let saved = try #require(try FocusResume.take(home: home))
            let restored = FocusSessionState(resuming: saved)
            let secondStart = Sample.midnight.addingTimeInterval(40)
            restored.start(at: now + .seconds(40), wallTime: secondStart)
            restored.pause(at: now + .seconds(120))
            #expect(restored.countdownFinished && restored.pendingSeconds == Sample.minute)
            try restored.save(to: store, recordTime: true)
            let log = try #require(store.items.first?.workLog)
            let pauseStart = Sample.midnight.addingTimeInterval(30.5)
            #expect(log.sessions.first?.spans == [
                PlanWorkSpan(start: Sample.midnight, end: pauseStart),
                PlanWorkSpan(start: secondStart, end: secondStart.addingTimeInterval(29.5))
            ])
            #expect(log.seconds(in: .init(start: pauseStart, end: secondStart)) == 0)
            #expect(log.totalSeconds == Sample.minute)
        }
    }

    @Test("两次保存各不足一分钟，秒数累积且保存后再次点击不重复记账")
    func fractionalMinutes() throws {
        try isolated { _, store, item in
            let timer = FocusSessionState(item: item, returnFilter: .init(scope: .day))
            let now = ContinuousClock.now
            timer.start(at: now, wallTime: Sample.midnight)
            timer.pause(at: now + .milliseconds(29_900))
            try timer.save(to: store, recordTime: true)
            #expect(store.items.first?.actualSeconds == 29 && store.items.first?.actualMinutes == nil)
            timer.start(at: now + .seconds(60), wallTime: Sample.midnight.addingTimeInterval(60))
            timer.pause(at: now + .seconds(91))
            try timer.save(to: store, recordTime: true)
            try timer.save(to: store, recordTime: true)
            let saved = try #require(store.items.first)
            let log = try #require(saved.workLog)
            #expect(saved.actualSeconds == Sample.minute && saved.actualMinutes == 1)
            #expect(log.sessions.count == 2 && Set(log.sessions.map(\.id)).count == 2)
        }
    }

    @Test("旧草稿与旧累计都保留，只有恢复后新计时归属具体日期")
    func legacyUndatedSeconds() throws {
        try isolated(history: Sample.history) { home, store, item in
            let legacy = FocusResume(schema: FocusPolicy.version, taskID: item.id, identity: item.reviewIdentity,
                                     original: item.note, draft: item.note, elapsed: 35, banked: 10,
                                     countdown: nil, sleep: 0)
            try legacy.persist(home: home)
            let value = try #require(try FocusResume.take(home: home))
            let timer = FocusSessionState(resuming: value)
            let now = ContinuousClock.now
            timer.start(at: now, wallTime: Sample.midnight)
            timer.pause(at: now + .seconds(15))
            try timer.save(to: store, recordTime: true)
            let saved = try #require(store.items.first)
            let log = try #require(saved.workLog)
            #expect(saved.actualSeconds == (Sample.history + 1) * Sample.minute)
            #expect(saved.actualMinutes == Sample.history + 1)
            #expect(log.sessions.first?.undatedSeconds == 45)
            #expect(log.seconds(in: DateInterval(start: PlanPolicy.earliest, end: PlanPolicy.latest)) == 15)
        }
    }

    @Test("旧草稿只有休眠秒数，确认后重试只累计一次且不生成日期")
    func legacySleepReplay() throws {
        try isolated { home, store, item in
            let legacy = FocusResume(schema: FocusPolicy.version, taskID: item.id, identity: item.reviewIdentity,
                                     original: item.note, draft: item.note, elapsed: .zero, banked: .zero,
                                     countdown: nil, sleep: Sample.minute)
            try legacy.persist(home: home)
            let value = try #require(try FocusResume.take(home: home))
            let first = FocusSessionState(resuming: value)
            first.resolveSleep(include: true)
            try first.save(to: store, recordTime: true)
            let replay = FocusSessionState(resuming: value)
            replay.resolveSleep(include: true)
            try replay.save(to: store, recordTime: true)
            let log = try #require(store.items.first?.workLog)
            #expect(log.totalSeconds == Sample.minute && log.undatedSeconds == Sample.minute)
            #expect(log.sessions.count == 1 && log.sessions.first?.spans.isEmpty == true)
        }
    }

    @Test("恢复前拒绝错配的时长、非专注记录、重叠的休眠日期和无效时钟")
    func invalidTiming() throws {
        let item = PlanItem(title: "检查输入")
        let timer = FocusSessionState(item: item, returnFilter: .init(scope: .day))
        let now = ContinuousClock.now
        timer.start(at: now, wallTime: Date(timeIntervalSinceReferenceDate: .nan))
        #expect(!timer.running && timer.message != nil)
        timer.start(at: now, wallTime: Sample.midnight)
        timer.prepareForSleep(at: now + .seconds(5))
        timer.finishSleep(at: now + .seconds(10))
        var draft = timer.checkpoint()
        let recorded = try #require(draft.work)
        try draft.validate()
        draft.work = .init(kind: .manual, spans: recorded.spans)
        #expect(throws: (any Error).self) { try draft.validate() }
        draft.work = .init(kind: .focus, spans: [], undatedSeconds: Sample.minute)
        #expect(throws: (any Error).self) { try draft.validate() }
        draft.work = recorded
        draft.sleepStartedAt = Sample.midnight
        #expect(throws: (any Error).self) { try draft.validate() }
    }

    @Test("保存失败保留时段，单独保存备注不结算，重试后只计一次")
    func failedWriteRetainsSpans() throws {
        try isolated { _, store, item in
            let timer = FocusSessionState(item: item, returnFilter: .init(scope: .day))
            let now = ContinuousClock.now
            timer.start(at: now, wallTime: Sample.midnight)
            timer.pause(at: now + .seconds(75))
            timer.noteDraft = String(repeating: "a", count: PlanPolicy.maxNote + 1)
            let before = timer.checkpoint()
            #expect(throws: (any Error).self) { try timer.save(to: store, recordTime: true) }
            #expect(timer.checkpoint() == before && store.items.first == item)
            timer.noteDraft = "下次继续"
            try timer.save(to: store, recordTime: false)
            #expect(timer.pendingSeconds == 75 && store.items.first?.workLog == nil)
            try timer.save(to: store, recordTime: true)
            let saved = try #require(store.items.first)
            let interval = DateInterval(start: Sample.midnight, duration: 75)
            #expect(saved.workLog?.seconds(in: interval) == 75)
            #expect(saved.actualSeconds == 75 && saved.note == timer.noteDraft)
            #expect(!timer.hasPendingDraft)
        }
    }

    @Test("其他任务已补录同一时间时，保留专注草稿，备注和时段都不写入")
    func manualOverlap() throws {
        try isolated { _, store, item in
            let timer = FocusSessionState(item: item, returnFilter: .init(scope: .day))
            let now = ContinuousClock.now
            timer.start(at: now, wallTime: Sample.midnight)
            timer.pause(at: now + .seconds(90))
            timer.noteDraft = "核对重叠时段"
            let draft = timer.checkpoint()

            let other = PlanItem(title: "核对资料")
            try store.save(other, replacing: nil)
            let saved = try #require(store.items.first { $0.id == other.id })
            let overlap = PlanWorkSpan(start: Sample.midnight.addingTimeInterval(30),
                                       end: Sample.midnight.addingTimeInterval(120))
            try store.recordWork(.init(kind: .manual, spans: [overlap]), for: saved, version: store.generation)
            #expect(throws: (any Error).self) { try timer.save(to: store, recordTime: true) }
            #expect(timer.checkpoint() == draft)
            #expect(store.items.first { $0.id == item.id } == item)
            #expect(store.items.first { $0.id == other.id }?.actualSeconds == 90)
        }
    }
}
