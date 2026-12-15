import Darwin
import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
struct WeekStoreTests {
    private typealias Object = [String: Any]
    private enum Sample {
        static let monday = DateComponents(year: 2020, month: 12, day: 28)
        static let localDate = "2020-12-28", invalidDate = "2020-02-31"
        static let legacy = 1, current = 2
        static let weeks = "weeks", entries = "entries", items = "items", schema = "schema", start = "start"
        static let day = "day", status = "status", moveCount = "moveCount"
        static let reason = "联调环境推迟", remoteID = "of_week_1", remoteTitle = "外部联调"
        static let summary = "完成准备\n核对排期", problems = "等待联调", improvements = "提前预约"
        static let rewritten = "已确认排期，提前预约。"
        static let blank = " \n", invalid = "不合法\u{0}"
        static let long = String(repeating: "字", count: PlanPolicy.maxNote + 1)
        static let next = PlanPolicy.weekDays
        static let later = next + next
    }

    private func day(_ offset: Int = 0) throws -> Date {
        let calendar = PlanPolicy.calendar
        let start = try #require(calendar.date(from: Sample.monday))
        return try #require(calendar.date(byAdding: .day, value: offset, to: start))
    }

    private func isolated(_ run: (PlanStore, URL, URL) throws -> Void) throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        try run(PlanStore(home: home), home, home.appending(path: PlanArchivePolicy.file))
    }

    private func archive(_ file: URL) throws -> Object {
        let bytes = try Data(contentsOf: file)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? Object)
    }

    private func remote(_ date: Date) -> OmniPlanRecord {
        OmniPlanRecord(id: Sample.remoteID, title: Sample.remoteTitle, project: nil, tags: [],
                       planned: date, due: nil, completed: nil, status: .open)
    }

    @Test("周复盘写作只读取和修改指定草稿，保留其他两栏和已保存快照")
    func writingUpdatesOnlySelectedDraft() throws {
        try isolated { store, _, file in
            let start = try day()
            let notes = WeekNotes(summary: Sample.summary, problems: Sample.problems, improvements: Sample.improvements)
            try store.saveWeek(start: start, notes: notes, version: store.generation)
            let bytes = try Data(contentsOf: file)
            let version = store.generation
            for field in WeekNotes.Field.allCases {
                let request = try WeekWriting(field: field, notes: notes, start: start, version: version, store: store)
                #expect(request.text == notes[keyPath: field.key])
                let next = try request.applying(Sample.rewritten, notes: notes, start: start, version: version, store: store)
                var expected = notes
                expected[keyPath: field.key] = Sample.rewritten
                #expect(next == expected)
                #expect(!request.matches(notes: next, start: start, version: version))
                #expect(throws: Problem.self) {
                    try WeekWriting(field: field, notes: .init(), start: start, version: version, store: store)
                }
            }
            #expect(store.weeks.first?.notes == notes && version == store.generation)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test("周复盘写作拒绝非法结果、切周、版本冲突、并发草稿和外部修改")
    func writingRejectsStaleOrInvalidReviews() throws {
        try isolated { store, home, _ in
            let start = try day(), next = try day(Sample.next)
            let version = store.generation
            let notes = WeekNotes(summary: Sample.summary)
            let request = try WeekWriting(field: .summary, notes: notes, start: start, version: version, store: store)
            for invalid in [Sample.blank, Sample.invalid, Sample.long, Sample.summary] {
                #expect(throws: Problem.self) {
                    try request.applying(invalid, notes: notes, start: start, version: version, store: store)
                }
            }
            #expect(!request.matches(notes: notes, start: next, version: version))
            #expect(!request.matches(notes: notes, start: start, version: UUID()))
            var changed = notes
            changed.problems = Sample.problems
            #expect(throws: Problem.self) {
                try request.applying(Sample.rewritten, notes: changed, start: start, version: version, store: store)
            }
            let other = PlanStore(home: home)
            try other.save(PlanItem(title: Sample.remoteTitle, planned: next), replacing: nil)
            #expect(throws: Problem.self) {
                try request.applying(Sample.rewritten, notes: notes, start: start, version: version, store: store)
            }
            #expect(throws: Problem.self) {
                try WeekWriting(field: .summary, notes: notes, start: start, version: version, store: store)
            }
        }
    }

    @Test func snapshotDistinguishesDelayedStatesAndOmitsPrivateSourceFields() throws {
        let monday = try day(), tuesday = try day(1), wednesday = try day(2)
        let privateNote = "个人备注", privateSource = "原始待办文本"
        let source = PlanMarkdown(line: 1, text: privateSource, heading: nil)
        let moved = PlanItem(title: "顺延", origin: .markdown, planned: wednesday, original: tuesday,
                             key: EntryKey(library: UUID(), document: UUID()), markdown: source, note: privateNote,
                             moves: [PlanMove(from: tuesday, to: wednesday, reason: Sample.reason, at: monday)])
        let late = PlanItem(title: "补交", status: .done, planned: monday, completed: tuesday)
        let open = PlanItem(title: "过期", origin: .omniFocus, planned: monday, remoteID: Sample.remoteID)
        let cancelled = PlanItem(title: "取消", status: .cancelled, planned: monday)
        let snapshot = try WeekSnapshot.capture(items: [moved, late, open, cancelled], start: monday, at: tuesday)
        #expect(snapshot.stats.open == 2 && snapshot.stats.cancelled == 1 && snapshot.stats.delayed == 3)
        #expect(snapshot.entries.contains { $0.id == moved.id && $0.delay == .moved })
        #expect(snapshot.entries.contains { $0.id == late.id && $0.delay == .late })
        #expect(snapshot.entries.contains { $0.id == open.id && $0.delay == .overdue })
        #expect(snapshot.entries.contains { $0.id == cancelled.id && $0.delay == .none })
        let bytes = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(WeekSnapshot.self, from: bytes) == snapshot)
        let raw = String(decoding: bytes, as: UTF8.self)
        for secret in [privateNote, privateSource, Sample.remoteID, Sample.reason] {
            #expect(!raw.contains(secret))
        }
    }

    @Test func frozenWeekSurvivesLiveEditsRemovalAndNotesOnlyUpdates() throws {
        try isolated { store, home, _ in
            let start = try day(), sunday = try day(Sample.next - 1)
            let complete = PlanItem(title: "本周完成", status: .done, planned: start, completed: start)
            let cancelled = PlanItem(title: "本周取消", status: .cancelled, planned: sunday)
            let extra = PlanItem(title: "临时处理", status: .done, planned: sunday, completed: sunday, extra: true)
            for item in [complete, cancelled, extra, PlanItem(title: "上周", planned: try day(-1)),
                         PlanItem(title: "下周", planned: try day(Sample.next)), PlanItem(title: "未排期")] {
                try store.save(item, replacing: nil)
            }
            try store.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: store.generation)
            let first = try #require(store.weeks.first)
            #expect(first.start == start && first.stats.total == 1 && first.stats.finished == 1)
            #expect(first.stats.rate == "100%" && first.stats.unplanned == 1 && first.stats.extras == 1)
            #expect(first.stats.cancelled == 1 && first.stats.entryCount == first.entries.count)
            #expect(Set(first.entries.map(\.id)) == [complete.id, cancelled.id, extra.id])

            let old = try #require(store.items.first { $0.id == complete.id })
            var edit = old
            edit.title = "新标题"
            edit.status = .todo
            edit.completed = nil
            try store.save(edit, replacing: old)
            let removed = try #require(store.items.first { $0.id == cancelled.id })
            try store.remove(removed)
            try store.configure(.init(group: .project))
            let notes = WeekNotes(summary: Sample.summary, problems: Sample.problems, improvements: Sample.improvements)
            try store.saveWeek(start: start, notes: notes, version: store.generation)

            let reopened = PlanStore(home: home)
            let frozen = try #require(reopened.weeks.first)
            #expect(reopened.weeks.count == 1 && frozen.savedAt == first.savedAt)
            #expect(frozen.stats.rate == first.stats.rate && frozen.entries.count == first.entries.count)
            #expect(frozen.entries.contains { $0.id == complete.id && $0.title == complete.title && $0.status == .done })
            #expect(frozen.notes.summary == Sample.summary && frozen.notes.problems == Sample.problems)
            #expect(frozen.notes.improvements == Sample.improvements && reopened.preferences.group == .project)
            try reopened.deleteWeek(start: start, version: reopened.generation)
            let final = PlanStore(home: home)
            #expect(final.issue == nil && final.weeks.isEmpty && final.items == store.items)
        }
    }

    @Test func cancelledOnlySnapshotReopensReadOnlyWithAccurateReviewFilters() throws {
        try isolated { store, home, file in
            let start = try day()
            let dropped = OmniPlanRecord(id: Sample.remoteID, title: Sample.remoteTitle, project: nil, tags: [],
                                         planned: start, due: nil, completed: nil, status: .dropped)
            try store.merge([dropped], links: [], at: start)
            try store.save(PlanItem(title: Sample.improvements,
                                    status: .cancelled, planned: start, extra: true), replacing: nil)
            try store.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: store.generation)
            let bytes = try Data(contentsOf: file)
            let raw = try archive(file)
            #expect(raw[Sample.schema] as? Int == Sample.current)
            let reopened = PlanStore(home: home)
            let saved = try #require(reopened.weeks.first)
            #expect(reopened.issue == nil && saved == store.weeks.first)
            #expect(saved.stats.total == .zero && saved.stats.unplanned == .zero)
            #expect(saved.stats.cancelled == reopened.items.count && saved.entries.count == reopened.items.count)
            #expect(saved.stats.rate == PlanCalendarLayout.valueMissing && saved.stats.fraction == .zero)
            for category in WeekReviewView.Category.allCases {
                let rows = saved.entries.filter(category.matches)
                #expect(rows.count == category.count(saved.stats))
            }
            let index = try WeekArchive(snapshots: reopened.weeks)
            #expect(try index.search(Sample.remoteTitle).first?.stats == saved.stats)
            #expect(try index.search(Sample.remoteTitle, filter: .open).isEmpty)
            #expect(try index.search(Sample.remoteTitle, filter: .delayed).isEmpty)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func mixedBatchFreezesOnlyTheSourceWeekBeforeMovingAcrossNewYear() throws {
        try isolated { store, home, _ in
            let start = try day(), next = try day(Sample.next), last = try day(Sample.later - 1)
            let pending = PlanItem(title: "待办", status: .doing, planned: start)
            let extra = PlanItem(title: "插入事项", planned: try day(2), extra: true)
            let existing = PlanItem(title: "下周既有", planned: next)
            let stay = PlanItem(title: "不移动", planned: try day(3))
            for item in [pending, extra, existing, stay] { try store.save(item, replacing: nil) }
            let assignments = [pending.id: next, extra.id: last, existing.id: last]
            let before = store.generation
            try store.reschedule(start: start, changes: assignments, reason: Sample.reason, version: before)
            #expect(store.generation != before && store.weeks.count == 1)
            let snapshot = try #require(store.weeks.first)
            #expect(Set(snapshot.entries.map(\.id)) == [pending.id, extra.id, stay.id])
            #expect(snapshot.entries.allSatisfy { $0.moveCount == 0 })
            for prior in [pending, extra, existing] {
                let updated = try #require(store.items.first { $0.id == prior.id })
                #expect(updated.original == prior.planned && updated.planned == assignments[prior.id])
                #expect(updated.moves.count == 1 && updated.moves.first?.reason == Sample.reason)
                #expect(updated.moves.first?.from == prior.planned && updated.moves.first?.to == updated.planned)
                #expect(updated.status == prior.status && updated.extra == prior.extra)
            }
            try store.reschedule(start: start, changes: [stay.id: next], reason: Sample.reason, version: store.generation)
            try store.saveWeek(start: next, notes: WeekNotes(summary: Sample.summary), version: store.generation)
            let reopened = PlanStore(home: home)
            #expect(reopened.items == store.items && reopened.weeks.count == 2)
            let source = try #require(reopened.weeks.first { $0.start == start })
            let target = try #require(reopened.weeks.first { $0.start == next })
            #expect(source.savedAt == snapshot.savedAt && source.entries.count == snapshot.entries.count)
            #expect(target.entries.count == assignments.count + 1 && target.entries.allSatisfy { $0.moveCount == 1 })
            try reopened.deleteWeek(start: start, version: reopened.generation)
            #expect(reopened.weeks.map(\.start) == [next] && reopened.items == store.items)
        }
    }

    @Test func movingOnlyNextWeekDoesNotArchiveTheSourceOrEditMarkdown() throws {
        try isolated { store, home, _ in
            let start = try day(), next = try day(Sample.next)
            let key = EntryKey(library: UUID(), document: UUID())
            let source = PlanMarkdown(line: 1, text: "保留待办原文", heading: "项目")
            let item = PlanItem(title: "排期", origin: .markdown, planned: next, key: key, markdown: source)
            try store.save(item, replacing: nil)
            try store.reschedule(start: start, changes: [item.id: try day(Sample.next + 1)],
                                 reason: Sample.reason, version: store.generation)
            let reopened = PlanStore(home: home)
            let moved = try #require(reopened.items.first)
            #expect(reopened.weeks.isEmpty && moved.markdown == source && moved.key == key)
            #expect(moved.original == next && moved.moves.count == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == [PlanArchivePolicy.file])
        }
    }

    @Test func reschedulingOmniFocusOnlyChangesLocalDatesAndClearingRedactsSnapshots() throws {
        try isolated { store, home, file in
            let start = try day(), next = try day(Sample.next)
            let local = PlanItem(title: "本地检查", planned: start)
            try store.save(local, replacing: nil)
            let record = remote(start)
            try store.merge([record], links: [], at: start)
            let synced = try #require(store.items.first { $0.remoteID == Sample.remoteID })
            try store.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: store.generation)
            try store.reschedule(start: start, changes: [synced.id: next], reason: Sample.reason, version: store.generation)
            try store.merge([record], links: [], at: start)
            let moved = try #require(store.items.first { $0.id == synced.id })
            #expect(moved.remotePlan == start && moved.planned == next && moved.status == synced.status)
            #expect(moved.title == synced.title && moved.remoteID == synced.remoteID)
            try store.merge([], links: [], at: start)
            #expect(store.weeks.first?.entries.count == 2)
            try store.clearRemote()
            let reopened = PlanStore(home: home)
            let week = try #require(reopened.weeks.first)
            #expect(week.entries.map(\.id) == [local.id] && week.stats.total == 1)
            #expect(week.notes.summary == Sample.summary && reopened.items.map(\.id) == [local.id])
            #expect(reopened.lastSync == nil && reopened.issue == nil)
            let raw = try String(contentsOf: file, encoding: .utf8)
            #expect(!raw.contains(Sample.remoteID) && !raw.contains(Sample.remoteTitle))
        }
    }

    @Test func rejectedRowsDatesAndReasonsNeverPartiallyCommit() throws {
        try isolated { store, _, file in
            let start = try day(), next = try day(Sample.next), later = try day(Sample.later)
            let valid = PlanItem(title: "可移动", planned: start)
            let blocked = [PlanItem(title: "已完成", status: .done, planned: start, completed: start),
                           PlanItem(title: "取消", status: .cancelled, planned: start),
                           PlanItem(title: "未排期"), PlanItem(title: "跨两周", planned: later),
                           PlanItem(title: "已在目标日", planned: next)]
            for row in blocked + [valid] { try store.save(row, replacing: nil) }
            try store.merge([remote(start)], links: [], at: start)
            try store.merge([], links: [], at: start)
            let missing = try #require(store.items.first { $0.missing })
            let before = try Data(contentsOf: file), version = store.generation, items = store.items
            @MainActor func move(_ changes: [UUID: Date], reason: String = Sample.reason) throws {
                try store.reschedule(start: start, changes: changes, reason: reason, version: version)
            }
            for id in blocked.map(\.id) + [missing.id, UUID()] {
                #expect(throws: Problem.self) { try move([valid.id: next, id: next]) }
            }
            for date in [start, later, Date.distantFuture, Date(timeIntervalSince1970: .nan)] {
                #expect(throws: Problem.self) { try move([valid.id: date]) }
            }
            #expect(throws: Problem.self) { try move([:]) }
            for reason in ["", "  ", "换\n行", String(repeating: "字", count: PlanPolicy.maxReason + 1)] {
                #expect(throws: Problem.self) { try move([valid.id: next], reason: reason) }
            }
            #expect(store.generation == version && store.items == items && store.weeks.isEmpty)
            #expect(try Data(contentsOf: file) == before)
            try store.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: version)
            let snapshot = try #require(store.weeks.first)
            #expect(!snapshot.entries.contains { $0.id == missing.id })
        }
    }

    @Test func fullMoveHistoryRejectsWholeBatchBeforeAutomaticArchiving() throws {
        try isolated { store, home, file in
            let start = try day(), following = try day(1), next = try day(Sample.next)
            let first = PlanItem(title: "可移动", planned: start)
            try store.save(first, replacing: nil)
            var locked = PlanItem(title: "历史已满", planned: start, original: start)
            for _ in 0..<PlanPolicy.maxMoves {
                let target = locked.planned == start ? following : start
                locked.moves.append(PlanMove(from: locked.planned, to: target, reason: Sample.reason, at: start))
                locked.planned = target
            }
            var data = try archive(file)
            data[Sample.items] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(store.items + [locked]))
            let baseline = try JSONSerialization.data(withJSONObject: data)
            try baseline.write(to: file)
            let reopened = PlanStore(home: home)
            try #require(reopened.issue == nil && reopened.items.count == 2)
            let changes = [first.id: next, locked.id: next]
            #expect(throws: Problem.self) {
                try reopened.reschedule(start: start, changes: changes, reason: Sample.reason, version: reopened.generation)
            }
            #expect(reopened.items == store.items + [locked] && reopened.weeks.isEmpty)
            #expect(try Data(contentsOf: file) == baseline)
        }
    }

    @Test func invalidNotesAndStaleGenerationsAreRejectedForEveryWeekWrite() throws {
        try isolated { store, _, file in
            let start = try day(), next = try day(Sample.next)
            let item = PlanItem(title: "验收", planned: start)
            try store.save(item, replacing: nil)
            let stale = store.generation
            try store.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: stale)
            let before = try Data(contentsOf: file), version = store.generation
            let long = String(repeating: "字", count: PlanPolicy.maxNote + 1)
            for bad in [long, "无效\u{0000}字符"] {
                for notes in [WeekNotes(summary: bad), WeekNotes(problems: bad), WeekNotes(improvements: bad)] {
                    #expect(throws: Problem.self) { try store.saveWeek(start: start, notes: notes, version: version) }
                }
            }
            let notMonday = try day(1)
            #expect(throws: Problem.self) { try store.saveWeek(start: notMonday, notes: WeekNotes(), version: version) }
            #expect(throws: Problem.self) { try store.saveWeek(start: start, notes: WeekNotes(), version: stale) }
            #expect(throws: Problem.self) { try store.deleteWeek(start: start, version: stale) }
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: [item.id: next], reason: Sample.reason, version: stale)
            }
            #expect(store.generation == version && store.weeks.first?.notes.summary == Sample.summary)
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test func directoryLockAndConflictingWriterLeaveNoHalfSavedSnapshotOrMove() throws {
        try isolated { store, home, file in
            let start = try day(), next = try day(Sample.next)
            let item = PlanItem(title: "联调", planned: start)
            try store.save(item, replacing: nil)
            let other = PlanStore(home: home)
            let version = store.generation, items = store.items
            let initial = try Data(contentsOf: file)
            let fd = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: [item.id: next], reason: Sample.reason, version: version)
            }
            try #require(flock(fd, LOCK_UN) == 0)
            #expect(store.generation == version && store.weeks.isEmpty && store.items == items)
            #expect(try Data(contentsOf: file) == initial)
            try other.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: other.generation)
            let concurrent = try Data(contentsOf: file)
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: [item.id: next], reason: Sample.reason, version: version)
            }
            #expect(store.generation == version && store.items == items && store.weeks.isEmpty)
            #expect(try Data(contentsOf: file) == concurrent)
        }
    }

    @Test func reloadPreservesPendingMovesAndCombinesIndependentReviewFieldsWithoutWriting() throws {
        try isolated { store, home, file in
            let start = try day(), next = try day(Sample.next)
            let item = PlanItem(title: "待安排", planned: start)
            try store.save(item, replacing: nil)
            let other = PlanStore(home: home)
            let draft = WeekScheduleDraft(changes: [item.id: next], reason: Sample.reason)
            let typed = WeekNotes(problems: Sample.problems)
            try other.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: other.generation)
            try other.save(PlanItem(title: "新增事项", planned: next), replacing: nil)
            let before = try Data(contentsOf: file), old = store.generation
            let notes = try store.reloadWeek(start: start, notes: typed, draft: draft, version: old)
            #expect(notes == WeekNotes(summary: Sample.summary, problems: Sample.problems))
            #expect(store.items == other.items && store.generation != old)
            #expect(try Data(contentsOf: file) == before)
            try store.reschedule(start: start, changes: draft.changes, reason: draft.reason, version: store.generation)
            try store.saveWeek(start: start, notes: notes, version: store.generation)
            let reopened = PlanStore(home: home)
            #expect(reopened.items.count == other.items.count && reopened.weeks.first?.notes == notes)
            #expect(reopened.items.first { $0.id == item.id }?.planned == next)
        }
    }

    @Test func overlappingDraftReloadPreservesBothRevisions() throws {
        try isolated { store, home, file in
            let start = try day(), next = try day(Sample.next)
            let item = PlanItem(title: "联调", planned: start)
            try store.save(item, replacing: nil)
            let other = PlanStore(home: home)
            let old = store.generation, prior = store.items
            try other.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: other.generation)
            try other.remove(try #require(other.items.first))
            let before = try Data(contentsOf: file)
            let draft = WeekScheduleDraft(changes: [item.id: next], reason: Sample.reason)
            #expect(throws: Problem.self) {
                try store.reloadWeek(start: start, notes: WeekNotes(), draft: draft, version: old)
            }
            #expect(throws: Problem.self) {
                try store.reloadWeek(start: start, notes: WeekNotes(summary: Sample.improvements),
                                     draft: WeekScheduleDraft(), version: old)
            }
            #expect(store.generation == old && store.items == prior && store.weeks.isEmpty)
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test func reportUsesOnlyAnArchivedWeekAndItsSavedNeighbour() throws {
        try isolated { store, _, file in
            let start = try day(), next = try day(Sample.next)
            let original = PlanItem(title: "上一周任务", planned: start)
            try store.save(original, replacing: nil)
            #expect(throws: Problem.self) { try store.weekReport(start: start, version: store.generation) }
            try store.saveWeek(start: next, notes: WeekNotes(summary: Sample.summary), version: store.generation)
            let old = store.generation
            let saved = try store.weekReport(start: next, version: old)
            #expect(saved.previous == nil && saved.week.notes.summary == Sample.summary)
            try store.saveWeek(start: start, notes: WeekNotes(), version: old)
            #expect(throws: Problem.self) { try store.weekReport(start: next, version: old) }
            let before = try Data(contentsOf: file), version = store.generation
            let refreshed = try store.weekReport(start: next, version: version)
            #expect(refreshed.previous?.start == start && refreshed.previous?.stats.total == 1)
            #expect(refreshed.week == saved.week && refreshed.items == store.items)
            #expect(store.generation == version)
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test func changedOnDiskRevisionBlocksFurtherOutputUntilReloaded() throws {
        try isolated { store, home, file in
            let start = try day()
            try store.merge([remote(start)], links: [])
            try store.saveWeek(start: start, notes: WeekNotes(), version: store.generation)
            let old = store.generation
            let report = try store.weekReport(start: start, version: old)
            #expect(report.week.stats.total == 1)
            try PlanStore(home: home).clearRemote()
            let after = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try store.checkRevision(old) }
            #expect(throws: Problem.self) { try store.weekReport(start: start, version: old) }
            store.reload()
            let refreshed = try store.weekReport(start: start, version: store.generation)
            #expect(refreshed.week.entries.isEmpty)
            #expect(try Data(contentsOf: file) == after)
        }
    }

    @Test func readsLegacyArchiveThenRejectsDamagedOrDuplicateWeeksWithoutOverwriting() throws {
        try isolated { store, home, file in
            let start = try day()
            try store.save(PlanItem(title: "旧版任务", planned: start), replacing: nil)
            let legacy = try archive(file)
            #expect(legacy[Sample.schema] as? Int == Sample.legacy && legacy[Sample.weeks] == nil)
            let upgraded = PlanStore(home: home)
            #expect(upgraded.items == store.items && upgraded.weeks.isEmpty && upgraded.issue == nil)
            try upgraded.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: upgraded.generation)
            let fresh = try archive(file)
            #expect(fresh[Sample.schema] as? Int == Sample.current)
            let saved = try #require((fresh[Sample.weeks] as? [Object])?.first)
            #expect(saved[Sample.start] as? String == Sample.localDate)
            var invalid = saved
            invalid[Sample.start] = Sample.invalidDate
            let entry = try #require((saved[Sample.entries] as? [Object])?.first)
            var samples = [[saved, saved], [invalid]]
            let badFields: Object = [Sample.day: PlanPolicy.weekDays, Sample.status: "unknown",
                                     Sample.moveCount: PlanPolicy.maxMoves + 1]
            for (key, value) in badFields {
                var badEntry = entry
                badEntry[key] = value
                var badWeek = saved
                badWeek[Sample.entries] = [badEntry]
                samples.append([badWeek])
            }
            for weeks in samples {
                var bad = fresh
                bad[Sample.weeks] = weeks
                let bytes = try JSONSerialization.data(withJSONObject: bad)
                try bytes.write(to: file)
                upgraded.reload()
                #expect(upgraded.issue != nil && upgraded.items == store.items)
                #expect(upgraded.weeks.first?.notes.summary == Sample.summary)
                #expect(throws: Problem.self) { try upgraded.deleteWeek(start: start, version: upgraded.generation) }
                #expect(try Data(contentsOf: file) == bytes)
            }
        }
    }
}
