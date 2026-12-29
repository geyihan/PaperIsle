import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("进展、实耗与排期独立保存")
struct PlanProgressTests {
    private enum Sample {
        static let title = "练习题", other = "工作安排", summary = "完成第一节", next = "整理错题", fix = "已核对"
        static let external = "sample-progress-task"
        static let single = 1
        static let clock = PlanClock(hour: 19, minute: .zero)
        static let estimate = 120, legacy = 5, reserved = 50
        static let spent = 40, before = 15, after = spent - before
        static let second = PlanWorkPolicy.secondsPerMinute
        static let oversized = String(repeating: title, count: PlanProgressPolicy.textLimit)
        static let control = "\u{0}"
        static let midnight = PlanPolicy.calendar.startOfDay(for: ActionFixture.now)
        static func minute(_ offset: Int) -> Date {
            midnight.addingTimeInterval(TimeInterval(offset * second))
        }
        static var now: Date { minute(spent) }
        static func session(start: Int = -before, end: Int = after) -> PlanWorkSession {
            .init(kind: .manual, spans: [.init(start: minute(start), end: minute(end))])
        }
    }

    private typealias S = Sample

    private func isolated(_ run: (PlanStore, URL) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try run(PlanStore(home: home), home)
    }

    @Test("跨日实耗分日计算，进展只有一条，已有固定分段和旧累计不重复")
    func simultaneous() throws {
        try isolated { store, home in
            let task = PlanItem(title: S.title, estimatedMinutes: S.estimate, actualMinutes: S.legacy)
            try store.save(task, replacing: nil)
            let parts = [PlanSchedulePart(day: S.midnight, clock: S.clock, minutes: S.reserved, schedulePinned: true)]
            let reserved = try store.saveScheduleParts(parts, for: task, version: store.generation, reason: S.next)
            let entry = PlanProgressRequest(item: reserved, version: store.generation)
            let session = S.session()
            let saved = try store.recordProgress(entry, summary: S.summary, next: S.next,
                                                  session: session, omniEnabled: false, now: S.now)
            #expect(saved.scheduleParts == parts && saved.scheduledPartMinutes == S.reserved)
            #expect(saved.actualMinutes == S.legacy + S.spent && saved.status == .todo)
            #expect(saved.progressLog?.entries.count == S.single && saved.latestProgress?.date == S.minute(S.after))
            #expect(saved.latestProgress?.sessionID == session.id)
            let spent = try #require(saved.workLog)
            #expect(spent.seconds(in: .init(start: S.minute(-S.spent), end: S.midnight)) == S.before * S.second)
            #expect(spent.seconds(in: .init(start: S.midnight, end: S.now)) == S.after * S.second)
            let remaining = try PlanRemainder(item: saved, now: S.now)
            #expect(remaining.gapMinutes == S.estimate - S.reserved - S.legacy - S.spent)
            #expect(throws: Problem.self) {
                try store.recordProgress(entry, summary: S.summary, next: S.next, session: session,
                                         omniEnabled: false, now: S.now)
            }
            #expect(throws: Problem.self) {
                try store.recordProgress(.init(item: saved, version: store.generation), summary: S.summary,
                                         next: S.next, session: session, omniEnabled: false, now: S.now)
            }
            let edited = try store.recordProgress(.init(item: saved, version: store.generation),
                                                  summary: S.fix, next: S.next, editing: entry.id,
                                                  omniEnabled: false, now: S.now)
            #expect(edited.latestProgress?.date == saved.latestProgress?.date && edited.workLog == spent)
            #expect(edited.latestProgress?.summary == S.fix && edited.scheduleParts == parts)
            let removed = try store.removeWork(session.id, for: edited, version: store.generation)
            #expect(removed.workLog == nil && removed.actualMinutes == S.legacy)
            #expect(removed.latestProgress?.summary == S.fix && removed.latestProgress?.sessionID == nil)
            #expect(PlanStore(home: home).items == [removed])
        }
    }

    @Test("隐藏任务重叠拒绝整次保存，相邻时段可补录并同时完成")
    func conflictAndCompletion() throws {
        try isolated { store, home in
            let task = PlanItem(title: S.title)
            let other = PlanItem(title: S.other)
            try store.save(task, replacing: nil)
            try store.save(other, replacing: nil)
            try store.recordWork(S.session(start: -S.before, end: .zero), for: other, version: store.generation)
            let request = PlanProgressRequest(item: task, version: store.generation)
            #expect(throws: Problem.self) {
                try store.recordProgress(request, summary: S.summary, next: S.next, session: S.session(),
                                         complete: true, omniEnabled: false, now: S.now)
            }
            #expect(store.generation == request.version && PlanStore(home: home).items.contains(task))
            let saved = try store.recordProgress(request, summary: S.summary, next: "",
                                                  session: S.session(start: .zero), complete: true,
                                                  omniEnabled: false, now: S.now)
            #expect(saved.status == .done && saved.completed == S.now)
            #expect(saved.actualMinutes == S.after && saved.progressLog?.entries.count == S.single)
            #expect(PlanStore(home: home).items.contains(saved))
        }
    }

    @Test("仅用时不升级进展，补记旧时段不覆盖最新一步，午夜结束归前一日")
    func backfill() throws {
        try isolated { store, home in
            let task = PlanItem(title: S.title)
            try store.save(task, replacing: nil)
            let time = try store.recordProgress(.init(item: task, version: store.generation), summary: "", next: "",
                                                session: S.session(start: .zero), omniEnabled: false, now: S.now)
            #expect(time.progressLog == nil && time.actualMinutes == S.after)
            #expect(!FileManager.default.fileExists(atPath: home.appending(path: PlanProgressUpgradeBackup.file).path))
            let later = try store.recordProgress(.init(item: time, version: store.generation), summary: "", next: S.next,
                                                 omniEnabled: false, now: S.now)
            let result = try store.recordProgress(.init(item: later, version: store.generation),
                                                  summary: S.summary, next: "", session: S.session(end: .zero),
                                                  omniEnabled: false, now: S.now)
            let first = try #require(result.progressLog?.entries.first)
            #expect(first.date < S.midnight && result.latestProgress == later.latestProgress)
            #expect(result.actualMinutes == S.spent)
            var tampered = result
            tampered.progressLog = nil
            #expect(throws: Problem.self) { try store.save(tampered, replacing: result) }
            #expect(throws: Problem.self) {
                try store.commitBatch([(before: result, after: tampered, reason: S.fix)], version: store.generation)
            }
        }
    }

    @Test("外部任务进展只写本机，不能代为完成，撤销补录后保留文字")
    func external() throws {
        try isolated { store, home in
            let remote = ActionFixture.item(S.external)
            let catalog = ActionFixture.catalog([remote])
            let record = OmniPlanRecord(id: S.external, title: S.title, project: remote.project,
                                        tags: [], planned: nil, due: nil, completed: nil, status: .open)
            try store.mergeSnapshot(.init(items: [record], catalog: catalog), links: [])
            let task = try #require(store.items.first)
            let request = PlanProgressRequest(item: task, version: store.generation)
            #expect(throws: Problem.self) {
                try store.recordProgress(request, summary: S.summary, next: S.next, omniEnabled: false)
            }
            #expect(throws: Problem.self) {
                try store.recordProgress(request, summary: S.summary, next: S.next, complete: true, omniEnabled: true)
            }
            let session = S.session()
            let saved = try store.recordProgress(request, summary: S.summary, next: S.next,
                                                  session: session, omniEnabled: true, now: S.now)
            let removed = try store.removeWork(session.id, for: saved, version: store.generation)
            #expect(removed.latestProgress?.sessionID == nil && removed.latestProgress?.next == S.next)
            #expect(removed.actualMinutes == nil && removed.workLog == nil && removed.note == task.note)
            #expect(removed.status == task.status && removed.remoteID == task.remoteID)
            #expect(PlanStore(home: home).items == [removed])
        }
    }

    @Test("无效文字、越界时间、重复记录、错误关联和倒序记录不能写入")
    func invalidInput() throws {
        let request = PlanProgressRequest(item: PlanItem(title: S.title), version: UUID())
        for text in ["", " ", S.oversized, S.control] {
            #expect(throws: Problem.self) {
                try request.applying(summary: text, next: "", session: nil, editing: nil, now: S.now)
            }
        }
        #expect(throws: Problem.self) {
            try request.applying(summary: S.summary, next: "", session: S.session(), editing: nil, now: S.midnight)
        }
        let old = PlanProgress(id: UUID(), date: S.midnight, summary: S.summary, next: "", sessionID: nil)
        let new = PlanProgress(id: UUID(), date: S.now, summary: "", next: S.next, sessionID: nil)
        let linked = PlanProgress(id: UUID(), date: S.now, summary: S.summary, next: S.next, sessionID: UUID())
        for rows in [[old, old], [new, old], [linked], []] {
            #expect(throws: Problem.self) { try PlanProgressLog(entries: rows).validate(workLog: nil) }
        }
    }

    @Test("未保存的计时与进展补录发生冲突时保留输入，修改文字不会增加用时")
    func draft() throws {
        var draft = PlanProgressDraft()
        draft.interval.start = S.midnight
        draft.interval.end = S.now
        #expect(!draft.ready)
        draft.summary = S.summary
        #expect(draft.ready)
        #expect(try draft.session(now: S.now, active: nil) == nil)
        let timer = FocusSessionState(item: PlanItem(title: S.other), returnFilter: .init(scope: .day))
        let start = ContinuousClock.now
        timer.start(at: start, wallTime: S.midnight)
        timer.pause(at: start + .seconds(S.second))
        draft.includeTime = true
        #expect(throws: Problem.self) { try draft.session(now: S.now, active: timer) }
        let row = PlanProgress(id: UUID(), date: S.now, summary: "", next: S.next, sessionID: nil)
        draft.select(row)
        #expect(draft.editing == nil && draft.summary == S.summary)
        draft = PlanProgressDraft()
        draft.select(row)
        #expect(!draft.changed)
        draft.summary = S.fix
        #expect(draft.ready)
        #expect(try draft.session(now: S.now, active: nil) == nil)
    }
}
