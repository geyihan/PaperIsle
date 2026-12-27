import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("甘特图单任务改期与写回边界")
struct GanttMoveTests {
    private enum Sample {
        static let id = "draft"
        static let title = "校对样稿"
        static let reason = "等待反馈"
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let afternoon = PlanClock(hour: 17, minute: .zero)
        static let remote = OmniCatalog.CompletionState(repeating: false, past: false, modified: nil)
        static let enabled: ExtensionPreferences = {
            var preferences = ExtensionPreferences()
            preferences.set(.omniFocus, enabled: true)
            return preferences
        }()

        static func snapshot(planned: Date?, due: Date?) -> OmniSnapshot {
            let task = OmniPlanRecord(id: id, title: title, project: nil, tags: [], planned: planned,
                                      due: due, completed: nil, status: .open)
            let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [id], parents: [:], tags: [],
                                      plannedDates: planned.map { [id: $0] } ?? [:], displayOnly: [],
                                      completionStates: [id: remote])
            return OmniSnapshot(items: [task], catalog: catalog)
        }

        static func reply(plan: Date, due: Date, repeating: Bool = false) throws -> Data {
            typealias Row = [String: Any]
            let state: Row = ["repeating": repeating, "past": false, "modified": NSNull()]
            let row: Row = ["id": id, "title": title, "project": NSNull(), "tags": [],
                            "status": TaskLinkStatus.open.rawValue, "completed": NSNull(), "parentID": NSNull(),
                            "planned": plan.timeIntervalSince1970 * 1_000, "due": due.timeIntervalSince1970 * 1_000,
                            "displayOnly": false, "completionState": state]
            let result: Row = ["count": 1, "items": [row], "folderCount": 0, "folders": [],
                               "projectCount": 0, "projects": [], "tagCount": 0, "tags": []]
            return try JSONSerialization.data(withJSONObject: result)
        }
    }

    private typealias S = Sample
    private let first: Date, second: Date, third: Date, fourth: Date
    private let calendar = PlanPolicy.calendar

    init() throws {
        first = try WeekPolicy.decode("2026-12-14")
        second = try #require(calendar.date(byAdding: .day, value: 1, to: first))
        third = try #require(calendar.date(byAdding: .day, value: 2, to: first))
        fourth = try #require(calendar.date(byAdding: .day, value: 3, to: first))
    }

    private func isolated(_ run: (PlanStore, URL) async throws -> Void) async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        try await run(PlanStore(home: home), home)
    }

    private func move(_ store: PlanStore, to day: Date) throws -> GanttMove {
        let item = try #require(store.items.first)
        return try GanttMove(item: item, target: day, version: store.generation, store: store)
    }

    @Test("预览不写盘，日期冲突可修正；同日、越界、超长或空原因都不能提交")
    func local() async throws {
        try await isolated { store, home in
            let due = try #require(calendar.date(bySettingHour: 8, minute: 0, second: 0, of: third))
            try store.save(PlanItem(title: S.title, status: .doing, planned: first, due: due), replacing: nil)
            let archive = home.appending(path: PlanArchivePolicy.file)
            let data = try Data(contentsOf: archive)
            let move = try move(store, to: fourth)
            let invalid = Date(timeIntervalSinceReferenceDate: .nan)
            #expect(throws: Problem.self) { try self.move(store, to: invalid) }
            for day in [invalid, first, fourth, .distantPast, .distantFuture] {
                #expect(throws: Problem.self) { try move.saveLocal(day: day, reason: S.reason, store: store) }
            }
            for reason in ["", " ", "两\n行", String(repeating: "长", count: PlanPolicy.maxReason + 1)] {
                #expect(throws: Problem.self) { try move.saveLocal(day: second, reason: reason, store: store) }
            }
            #expect(throws: Problem.self) { try move.remoteDraft(day: second, store: store) }
            #expect(try Data(contentsOf: archive) == data)
            try move.saveLocal(day: due, reason: S.reason, store: store)
            let result = try #require(PlanStore(home: home).items.first)
            #expect(result.status == .doing && result.planned == third && result.original == first && result.due == due)
            #expect(result.moves.count == 1 && result.moves.first?.reason == S.reason)
            #expect(result.moves.first?.from == first && result.moves.first?.to == third)
            #expect(throws: Problem.self) { try move.saveLocal(day: second, reason: S.reason, store: store) }
        }
    }

    @Test("本机保留的下午时刻不能越过 OmniFocus 零点截止，失败时不改档案")
    func localOverrideAgainstMidnight() async throws {
        try await isolated { store, home in
            try store.mergeSnapshot(S.snapshot(planned: first, due: third), links: [])
            let original = try #require(store.items.first)
            try store.updateTimeBlock(original, day: first, clock: S.afternoon, estimatedMinutes: nil,
                                      reason: "", version: store.generation)
            let change = try move(store, to: third)
            let archive = home.appending(path: PlanArchivePolicy.file)
            let data = try Data(contentsOf: archive)
            #expect(throws: Problem.self) { try change.validate(day: third, remote: false) }
            #expect(throws: Problem.self) { try change.saveLocal(day: third, reason: S.reason, store: store) }
            #expect(throws: Problem.self) {
                try change.saveLocalShift(day: third, syncDue: false, durationDays: nil, reason: S.reason, store: store)
            }
            #expect(store.generation == change.version && store.items == [change.item])
            #expect(try Data(contentsOf: archive) == data)
            try change.validate(day: second, remote: false)
            try change.saveLocal(day: second, reason: S.reason, store: store)
            let saved = try #require(store.items.first)
            #expect(saved.planned == second && saved.plannedClock == S.afternoon)
            #expect(saved.remotePlan == first && saved.due == third)
        }
    }

    @Test("本地全天截止当天可排，单独提前精确截止不能早于已排时刻")
    func localTimedDeadline() async throws {
        try await isolated { store, _ in
            let task = PlanItem(title: S.title, planned: first, due: second, plannedClock: S.afternoon)
            try store.save(task, replacing: nil)
            let change = try move(store, to: second)
            try change.validate(day: second, remote: false)
            try change.saveLocalShift(day: second, syncDue: false, durationDays: nil, reason: S.reason, store: store)
            let scheduled = try #require(store.items.first)
            #expect(scheduled.planned == second && scheduled.plannedClock == S.afternoon)
            let morning = try #require(S.morning.exactDate(on: third))
            var updated = scheduled
            updated.due = morning
            try store.save(updated, replacing: scheduled)
            let deadline = try GanttMove(item: updated, target: second, version: store.generation,
                                         store: store, kind: .moveDue)
            #expect(throws: Problem.self) { try deadline.remoteDueDate(day: second) }
            #expect(throws: Problem.self) { try deadline.saveLocalDue(day: second, store: store) }
            #expect(store.generation == deadline.version && store.items == [updated])
        }
    }

    @Test("改期不改写 Markdown 原文、来源或历史，旧预览无法覆盖其他窗口")
    func markdownAndStaleWindow() async throws {
        try await isolated { store, home in
            let source = PlanMarkdown(line: 1, text: S.title, heading: nil)
            let key = EntryKey(library: UUID(), document: UUID())
            try store.save(PlanItem(title: S.title, origin: .markdown, planned: first, key: key, markdown: source),
                           replacing: nil)
            let move = try move(store, to: second)
            let other = PlanStore(home: home)
            try self.move(other, to: third).saveLocal(day: third, reason: S.reason, store: other)
            #expect(throws: Problem.self) { try move.saveLocal(day: second, reason: S.reason, store: store) }
            let saved = try #require(PlanStore(home: home).items.first)
            #expect(saved.planned == third && saved.key == key && saved.markdown == source && saved.moves.count == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == [PlanArchivePolicy.file])
        }
    }

    @Test("筛选和日期范围不能把任务组、重复系列、历史实例或继承排期变成可拖动任务")
    func access() throws {
        let parents = ["hidden": "group", "child": "series", "inherited": "group", "orphan": "closed"]
        let ids = ["group", "hidden", "child", "series", "history", "inherited", "closed", "orphan", "protected", "leaf"]
        let items = ids.map { id in
            PlanItem(title: id, origin: .omniFocus, status: id == "closed" ? .cancelled : .todo,
                     planned: id == "inherited" ? nil : id == "hidden" ? fourth : first, remoteID: id)
        }
        var states = Dictionary(uniqueKeysWithValues: ids.map { ($0, S.remote) })
        states["series"] = .init(repeating: true, past: false, modified: nil)
        states["history"] = .init(repeating: false, past: true, modified: nil)
        var catalog = OmniCatalog(folders: [], projects: [], taskIDs: ids, parents: parents, tags: [],
                                  plannedDates: [:], displayOnly: ["protected"], completionStates: states)
        let rows = try GanttProjection.make(items: items, catalog: catalog, preferences: .init(),
                                            filter: .init(focus: first), interval: .init(start: first, end: second),
                                            now: first).projects.flatMap(\.rows)
        #expect(rows.contains { $0.item.title == "group" && !$0.canMove })
        #expect(rows.contains { $0.item.title == "inherited" && $0.inherited && !$0.canMove })
        #expect(rows.filter(\.canMove).map(\.item.title) == ["leaf"])
        catalog.completionStates = nil
        let legacy = GanttMove.Access(catalog: catalog, items: items)
        #expect(!items.contains(where: legacy.canMove))
        var item = PlanItem(title: S.title, planned: first)
        #expect(legacy.canMove(item))
        for status in [PlanStatus.done, .cancelled] {
            item.status = status
            #expect(!legacy.canMove(item))
        }
        item.status = .todo
        item.moves = Array(repeating: .init(from: first, to: second, reason: S.reason, at: first),
                           count: PlanPolicy.maxMoves)
        #expect(!legacy.canMove(item))
        #expect(!legacy.canMove(PlanItem(title: S.title, due: fourth)))
        #expect(!legacy.canMove(PlanItem(title: S.title, origin: .omniFocus, planned: first, remoteID: S.id, missing: true)))
    }

    @Test("本机排期可独立修改，回到上游原日不发写入，同日超过截止时刻禁止同步")
    func overrideAndDeadline() async throws {
        try await isolated { store, _ in
            let original = try #require(calendar.date(bySettingHour: 10, minute: 30, second: 0, of: first))
            let due = try #require(calendar.date(bySettingHour: 9, minute: 0, second: 0, of: third))
            try store.mergeSnapshot(S.snapshot(planned: original, due: due), links: [])
            try move(store, to: second).saveLocal(day: second, reason: S.reason, store: store)
            let move = try move(store, to: first)
            #expect(move.remoteTime == original && move.item.remotePlan == first && move.item.planned == second)
            #expect(throws: Problem.self) { try move.remoteDraft(day: first, store: store) }
            #expect(throws: Problem.self) { try move.remoteDraft(day: third, store: store) }
            try move.validate(day: third, remote: false)
            try move.saveLocal(day: first, reason: S.reason, store: store)
            #expect(store.items.first?.planned == first && store.items.first?.remotePlan == first)
            try store.mergeSnapshot(S.snapshot(planned: nil, due: due), links: [])
            let unscheduled = try #require(store.items.first)
            var scheduled = unscheduled
            scheduled.planned = first
            try store.save(scheduled, replacing: unscheduled)
            let local = try self.move(store, to: second)
            #expect(throws: Problem.self) { try local.remoteDraft(day: second, store: store) }
            try local.validate(day: second, remote: false)
        }
    }

    @Test("跨夏令时保持墙钟时刻与秒的小数部分，缺失和歧义时间必须人工处理")
    func clock() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        var cal = calendar
        cal.timeZone = zone
        func date(_ month: Int, _ day: Int, _ hour: Int) throws -> Date {
            try #require(cal.date(from: .init(year: 2026, month: month, day: day, hour: hour, minute: 30, second: 5)))
        }
        let spring = try date(3, 8, 0), fall = try date(11, 1, 0)
        let original = try date(3, 7, 9).addingTimeInterval(0.5)
        let next = try date(3, 8, 9).addingTimeInterval(0.5)
        #expect(try GanttMove.preservingTime(original, on: spring, in: zone) == next)
        #expect(throws: Problem.self) { try GanttMove.preservingTime(date(3, 7, 2), on: spring, in: zone) }
        #expect(throws: Problem.self) { try GanttMove.preservingTime(date(10, 31, 1), on: fall, in: zone) }
    }

    @Test("显式写回保留原时刻和截止，回读前不改本机，拒绝旧草稿和夹带的其他变更")
    func writeAndVerify() async throws {
        try await isolated { store, _ in
            let original = try #require(calendar.date(bySettingHour: 9, minute: 30, second: 5, of: first))
            let expected = try #require(calendar.date(bySettingHour: 9, minute: 30, second: 5, of: third))
            let due = fourth
            try store.mergeSnapshot(S.snapshot(planned: original, due: due), links: [])
            try move(store, to: second).saveLocal(day: second, reason: S.reason, store: store)
            let move = try move(store, to: third)
            let draft = try move.remoteDraft(day: third, store: store)
            let change = try draft.change()
            #expect(store.items.first == move.item && change.reschedule == S.remote)
            #expect(change.before?.planned == original && change.after.planned == expected && change.after.due == due)
            var modified = draft
            modified.values.title = S.reason
            #expect(throws: Problem.self) { try modified.change() }
            let sync = OmniRefreshController { _ in throw PlanPolicy.invalid }
            sync.configure(S.enabled, foreground: true, blocked: true)
            let writer = OmniTaskWriter { data in
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .millisecondsSince1970
                let payload = try decoder.decode(OmniTaskChange.self, from: data)
                guard payload.reschedule == S.remote, payload.after.planned == expected,
                      payload.after.due == due, payload.note == nil else { throw PlanPolicy.invalid }
                return try JSONEncoder().encode(["id": S.id])
            }
            let reader = OmniPlanReader { try S.reply(plan: expected, due: due) }
            let result = try await OmniWriteback().apply(draft, store: store, sync: sync, preferences: { S.enabled },
                                                         writer: writer, reader: reader, links: { [] })
            guard case .saved(let saved) = result else { throw PlanArchivePolicy.stale }
            #expect(saved.original == first && saved.planned == third && saved.remotePlan == third && saved.due == due)
            #expect(saved.moves.count == 2 && saved.moves.last?.reason == PlanArchivePolicy.remoteMove)
            #expect(throws: Problem.self) { try move.remoteDraft(day: third, store: store) }
        }
    }

    @Test("本机有覆盖日期时同步平移使用远端跨度，仅改截止日允许保留本机覆盖")
    func verifyRemoteDeadlineWithLocalOverride() async throws {
        try await isolated { store, home in
            let plan = first, due = fourth
            let newDue = try #require(calendar.date(byAdding: .day, value: 3, to: due))
            try store.mergeSnapshot(S.snapshot(planned: plan, due: due), links: [])
            try move(store, to: third).saveLocal(day: third, reason: S.reason, store: store)
            let shift = try move(store, to: fourth)
            let change = try shift.remoteShiftBothDraft(day: fourth, store: store).change()
            #expect(change.after.planned == fourth && change.after.due == newDue)
            var wrong = change.after
            wrong.due = calendar.date(byAdding: .day, value: 1, to: due)
            let modified = OmniTaskChange(id: change.id, before: change.before, after: wrong, note: nil,
                                          reschedule: change.reschedule, rescheduleMode: change.rescheduleMode)
            #expect(throws: Problem.self) { try modified.validate() }
            let deadline = try GanttMove(item: shift.item, target: newDue, version: store.generation,
                                         store: store, kind: .moveDue)
            let draft = try deadline.remoteDueDraft(day: newDue, store: store)
            let sync = OmniRefreshController { _ in throw PlanPolicy.invalid }
            sync.configure(S.enabled, foreground: true, blocked: true)
            let writer = OmniTaskWriter { _ in try JSONEncoder().encode(["id": S.id]) }
            let reader = OmniPlanReader { try S.reply(plan: plan, due: newDue) }
            let result = try await OmniWriteback().apply(draft, store: store, sync: sync, preferences: { S.enabled },
                                                         writer: writer, reader: reader, links: { [] })
            guard case .saved = result else { throw PlanArchivePolicy.stale }
            let saved = try #require(PlanStore(home: home).items.first)
            #expect(saved.planned == third && saved.remotePlan == first && saved.due == newDue)
        }
    }

    @Test("写入后任务变为重复系列，即使回读日期一致也不能宣称成功或重试")
    func changedSeriesDuringVerification() async throws {
        try await isolated { store, _ in
            let due = fourth, desired = second
            try store.mergeSnapshot(S.snapshot(planned: first, due: due), links: [])
            let draft = try move(store, to: desired).remoteDraft(day: desired, store: store)
            let sync = OmniRefreshController { _ in throw PlanPolicy.invalid }
            sync.configure(S.enabled, foreground: true, blocked: true)
            let writer = OmniTaskWriter { _ in try JSONEncoder().encode(["id": S.id]) }
            let reader = OmniPlanReader { try S.reply(plan: desired, due: due, repeating: true) }
            let result = try await OmniWriteback().apply(draft, store: store, sync: sync, preferences: { S.enabled },
                                                         writer: writer, reader: reader, links: { [] })
            guard case .needsRefresh(let reason) = result else { throw PlanArchivePolicy.stale }
            #expect(reason == OmniWritePolicy.reconcile && sync.requiresRefresh)
            #expect(store.items.first?.planned == desired && store.items.first?.moves.count == 1)
            #expect(throws: Problem.self) { try sync.beginWrite(.editor) }
        }
    }
}
