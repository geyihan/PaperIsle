import Foundation
import Testing
@testable import PaperIsle

@Suite("专注轮次、休眠和退出恢复")
@MainActor
struct FocusRoundTests {
    private func newSession(_ task: PlanItem = PlanItem(title: "专注")) -> FocusSessionState {
        .init(item: task, returnFilter: .init(scope: .day))
    }

    @Test("重复选择不中断，切换不丢秒，短暂停顿保留小数秒")
    func switching() {
        let session = newSession()
        let now = ContinuousClock.now
        session.start(at: now)
        session.advance(to: now + .milliseconds(30_500))
        session.reset(to: .stopwatch)
        #expect(session.running && session.pendingSeconds == 30)
        session.pause(at: now + .milliseconds(30_500))
        session.reset(to: .countdown(minutes: 25))
        session.start(at: now + .seconds(40))
        session.pause(at: now + .milliseconds(69_500))
        #expect(session.pendingMinutes == 1)
        #expect(session.bankedSeconds == 30)
        session.advance(to: now + .seconds(100))
        #expect(session.pendingSeconds == 60)
        session.reset(to: .countdown(minutes: Int.max))
        #expect(session.mode == .countdown(minutes: 25))
    }

    @Test("节流后倒计时到点只提示一次，下一轮保留工时")
    func completion() {
        let session = newSession()
        let now = ContinuousClock.now
        var finishes = 0
        session.onCountdownFinished = { finishes += 1 }
        session.reset(to: .countdown(minutes: 1))
        session.start(at: now)
        session.advance(to: now + .seconds(300))
        session.start()
        session.advance(to: now + .seconds(600))
        #expect(!session.running && session.countdownFinished)
        #expect(session.pendingSeconds == 60 && finishes == 1)
        session.nextRound()
        session.start(at: now)
        session.pause(at: now + .seconds(60))
        #expect(finishes == 2 && session.pendingMinutes == 2)
    }

    @Test("休眠时间由用户选择，重复唤醒不追加，倒计时不越界", arguments: [true, false])
    func sleep(include: Bool) {
        let session = newSession()
        let now = ContinuousClock.now
        session.reset(to: .countdown(minutes: 25))
        session.start(at: now)
        session.prepareForSleep(at: now + .seconds(120))
        session.finishSleep(at: now + .seconds(3_720))
        session.finishSleep(at: now + .seconds(5_000))
        #expect(!session.running && session.sleepSeconds == 3600 && session.pendingMinutes == 2)
        session.resolveSleep(include: include)
        session.resolveSleep(include: !include)
        #expect(session.pendingMinutes == (include ? 25 : 2))
    }

    private func isolated(_ run: (URL) throws -> Void) throws {
        let fs = FileManager.default
        let dir = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: dir) }
        try run(dir)
    }

    @Test("退出草稿仅可领取一次，恢复不计离线时间，累计仅一次")
    func restart() throws {
        try isolated { root in
            let store = PlanStore(home: root)
            let task = PlanItem(title: "备课", estimatedMinutes: 45)
            try store.save(task, replacing: nil)
            let current = try #require(store.items.first)
            let session = newSession(current)
            session.noteDraft = "下次继续"
            session.elapsedSeconds = 59
            session.reset(to: .countdown(minutes: 25))
            session.elapsedSeconds = 61
            let snapshot = session.checkpoint()
            try snapshot.persist(home: root)
            #expect(throws: (any Error).self) { try snapshot.persist(home: root) }
            let value = try #require(try FocusResume.take(home: root))
            #expect(value == snapshot)
            #expect(try FocusResume.take(home: root) == nil)
            let resumed = FocusSessionState(resuming: value)
            #expect(resumed.pendingMinutes == 2 && !resumed.running)
            #expect(resumed.noteDraft == session.noteDraft)
            try resumed.save(to: store, recordTime: true)
            try resumed.save(to: store, recordTime: true)
            #expect(store.items.first?.actualMinutes == 2)
            #expect(store.items.first?.estimatedMinutes == 45)
            #expect(!resumed.hasPendingDraft)
        }
    }

    @Test("同任务更换筛选重新建立范围，日报保存期间不能切换或退出")
    func scopeChangeAndInFlightWrite() throws {
        try isolated { root in
            let model = Workspace(files: WorkspaceFiles(home: root))
            let item = PlanItem(title: "测试切换专注")
            try model.plans.save(item, replacing: nil)
            model.startFocusSession(item, returnFilter: .init(scope: .week))
            let active = try #require(model.focusSession)
            model.startFocusSession(item, returnFilter: .init(scope: .day))
            #expect(model.focusSession === active)
            active.savingDaily = true
            let filtered = PlanFilter(scope: .day, source: .local, selected: [PlanProjection.unassigned])
            model.startFocusSession(item, returnFilter: filtered)
            #expect(model.focusSession === active)
            #expect(!model.stageFocusExit())
            #expect(active.message == FocusPolicy.dailyBlocked)
            active.savingDaily = false
            model.startFocusSession(item, returnFilter: filtered)
            let scoped = try #require(model.focusSession)
            #expect(scoped !== active && scoped.returnFilter == filtered)
            #expect(scoped.focusGroup == model.plans.preferences.group)
            model.endFocusSession(reopenPlanner: false)
        }
    }

    @Test("从工作区退出再启动，发生备注冲突时保留双方记录")
    func workspaceRestart() throws {
        try isolated { root in
            let files = WorkspaceFiles(home: root)
            let first = Workspace(files: files)
            try first.plans.save(PlanItem(title: "校对"), replacing: nil)
            let original = try #require(first.plans.items.first)
            first.startFocusSession(original, returnFilter: .init(scope: .week))
            let active = try #require(first.focusSession)
            active.noteDraft = "专注中记录"
            active.elapsedSeconds = 65
            active.start()
            #expect(first.stageFocusExit())
            #expect(!active.running)
            let second = Workspace(files: files)
            var changed = original
            changed.note = "其他编辑"
            try second.plans.save(changed, replacing: original)
            second.resumeFocusIfNeeded()
            let resumed = try #require(second.focusSession)
            second.resumeFocusIfNeeded()
            #expect(second.focusSession === resumed)
            #expect(resumed.pendingMinutes == 1 && !resumed.running)
            #expect(throws: (any Error).self) { try resumed.save(to: second.plans, recordTime: true) }
            #expect(resumed.noteDraft == active.noteDraft && resumed.pendingMinutes == 1)
            #expect(second.plans.items.first?.note == changed.note)
            #expect(second.plans.items.first?.actualMinutes == nil)
            #expect(second.stageFocusExit())
            #expect(try FocusResume.take(home: root)?.draft == active.noteDraft)
        }
    }

    @Test("损坏的记录不会被覆盖，越界值在恢复前拒绝")
    func invalid() throws {
        try isolated { root in
            let path = root.appending(path: FocusPolicy.file)
            let bytes = Data("broken".utf8)
            try bytes.write(to: path)
            #expect(throws: (any Error).self) { try FocusResume.take(home: root) }
            #expect(try Data(contentsOf: path) == bytes)
            let unsafe = FocusResume(schema: FocusPolicy.version, taskID: UUID(), identity: UUID(),
                original: "", draft: "", elapsed: Int.max, banked: Int.min, countdown: Int.max, sleep: -1)
            #expect(throws: (any Error).self) { try unsafe.validate() }
        }
    }
}
