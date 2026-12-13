import Darwin
import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
struct PlanStoreTests {
    private typealias Config = PlanArchivePolicy
    private let key = EntryKey(library: UUID(), document: UUID())
    private let taskID = "island_7"
    private let calendar = PlanPolicy.calendar
    private let starting = Date(timeIntervalSince1970: 1_800_000_000)

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: starting)))
    }

    private func isolated(_ run: (PlanStore, URL, URL) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        try run(PlanStore(home: home), home, home.appending(path: Config.file))
    }

    private func external(_ title: String = "检索验收", planned: Date? = nil, completed: Date? = nil,
                          status: TaskLinkStatus = .open, id: String? = nil) -> OmniPlanRecord {
        OmniPlanRecord(id: id ?? taskID, title: title,
                       project: PlanFacet(id: "proj", path: ["工作", "验收"]),
                       tags: [PlanFacet(id: "tag", path: ["交付", "研发"])], planned: planned,
                       due: starting, completed: completed, status: status)
    }

    private func link(anchor: Clipping? = nil) -> TaskLink {
        TaskLink(id: UUID(), key: key, anchor: anchor, title: "检查来源", created: starting,
                 remoteID: taskID, status: .open, checked: starting)
    }

    @Test func localSchedulingNormalizesDatesGuardsHistoryAndRestoresPreferences() throws {
        try isolated { store, home, file in
            let prefs = PlanPreferences(group: .project, pinned: ["t1"], hidden: ["t2"],
                                        collapsed: ["t3"], hideEmpty: false)
            try store.configure(prefs)
            let before = store.generation
            let initial = PlanItem(title: "写验收说明")
            try store.save(initial, replacing: nil)
            #expect(before != store.generation)
            var edit = initial
            edit.planned = starting
            try store.save(edit, replacing: initial)
            let scheduled = try #require(store.items.first)
            let first = try day(0)
            #expect(scheduled.original == first && scheduled.planned == first && scheduled.moves.isEmpty)
            edit = scheduled
            edit.planned = try day(1)
            for invalid in ["", " ", "需要\n两行", String(repeating: "甲", count: PlanPolicy.maxReason + 1)] {
                #expect(throws: Problem.self) { try store.save(edit, replacing: scheduled, reason: invalid) }
            }
            #expect(store.items == [scheduled])
            try store.save(edit, replacing: scheduled, reason: "  等待测试环境  ")
            let moved = try #require(store.items.first)
            #expect(moved.id == initial.id && moved.original == first)
            #expect(moved.moves.first?.from == first && moved.moves.first?.to == edit.planned)
            #expect(moved.moves.first?.reason == "等待测试环境")
            #expect(throws: Problem.self) { try store.save(edit, replacing: scheduled, reason: "旧表单") }
            edit = moved
            edit.moves.removeAll()
            #expect(throws: Problem.self) { try store.save(edit, replacing: moved) }
            edit = moved
            edit.planned = nil
            try store.save(edit, replacing: moved, reason: "暂停")
            let paused = try #require(store.items.first)
            #expect(paused.planned == nil && paused.original == first && paused.moves.last?.to == nil)
            edit = paused
            edit.planned = try day(2)
            try store.save(edit, replacing: paused)
            let restored = PlanStore(home: home)
            let item = try #require(restored.items.first)
            #expect(restored.preferences == prefs && restored.issue == nil && restored.lastSync == nil)
            #expect(item.original == first && item.moves.count == 3 && item.moves.last?.from == nil)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == Desktop.privateFileMode)
            try restored.remove(item)
            #expect(PlanStore(home: home).items.isEmpty)
        }
    }

    @Test func markdownIdentityIsIndependentOfDisplayTitleAndOnlyWritesPlanArchive() throws {
        try isolated { store, home, _ in
            let source = PlanMarkdown(line: 7, text: "待办原文", heading: "范围")
            let original = PlanItem(title: "验收", origin: .markdown, key: key, markdown: source)
            try store.save(original, replacing: nil)
            var duplicate = original
            duplicate.id = UUID()
            duplicate.title = "已重命名"
            #expect(throws: Problem.self) { try store.save(duplicate, replacing: nil) }
            duplicate.key = EntryKey(library: UUID(), document: key.document)
            try store.save(duplicate, replacing: nil)
            var edit = original
            edit.status = .done
            edit.completed = starting
            try store.save(edit, replacing: original)
            #expect(PlanStore(home: home).items == [duplicate, edit])
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == [Config.file])
        }
    }

    @Test func remoteMergePreservesLocalEditsUntilUpstreamPlanChanges() throws {
        try isolated { store, home, _ in
            let local = PlanItem(title: "检索验收")
            try store.save(local, replacing: nil)
            let signed = link()
            try store.merge([external()], links: [signed], at: starting)
            let initial = try #require(store.items.first { $0.remoteID == taskID })
            #expect(initial.key == key && initial.anchor == nil && initial.libraryName == nil)
            #expect(initial.due == starting && initial.planned == nil && initial.original == nil)
            #expect(initial.tags.first?.path == ["交付", "研发"])
            #expect(initial.project?.path == ["工作", "验收"])
            var invalid = initial
            invalid.title = "错误修改"
            #expect(throws: Problem.self) { try store.save(invalid, replacing: initial) }
            #expect(throws: Problem.self) { try store.remove(initial) }
            var override = initial
            override.planned = try day(1)
            override.extra = true
            override.note = "本机补充"
            try store.save(override, replacing: initial)
            try store.merge([external("修改任务名")], links: [signed], at: starting)
            let same = try #require(store.items.first { $0.id == initial.id })
            #expect(same.planned == override.planned && same.note == override.note && same.extra)
            let stamp = try day(2)
            let updated = external("已完成", planned: stamp, completed: starting, status: .completed)
            try store.merge([updated], links: [], at: stamp)
            try store.merge([updated], links: [], at: stamp)
            let synced = try #require(store.items.first { $0.id == initial.id })
            #expect(store.items.count == 2 && synced.status == .done && synced.completed == starting)
            #expect(synced.key == nil && synced.note == override.note && synced.moves.count == 1)
            #expect(synced.planned == stamp && synced.remotePlan == stamp && synced.original == override.planned)
            try store.merge([external(status: .dropped)], links: [], at: stamp)
            let cleared = try #require(store.items.first { $0.id == initial.id })
            #expect(cleared.planned == nil && cleared.completed == nil && cleared.status == .cancelled)
            #expect(cleared.original == override.planned && cleared.moves.count == 2)
            try store.merge([], links: [], at: stamp)
            let restored = PlanStore(home: home)
            #expect(restored.lastSync == stamp && restored.items.contains { $0.id == initial.id && $0.missing })
            try restored.merge([external()], links: [signed], at: stamp)
            #expect(restored.items.contains { $0.id == initial.id && !$0.missing && $0.key == key })
            try restored.clearRemote()
            #expect(restored.items == [local] && restored.lastSync == nil)
            #expect(PlanStore(home: home).items == [local])
        }
    }

    @Test func droppedAndRestoredUpstreamUsesTheSameLocalRecordAndSchedule() throws {
        try isolated { store, home, file in
            let date = try day(1), adjusted = try day(2)
            let signed = link()
            try store.merge([external(planned: date)], links: [signed], at: starting)
            let original = try #require(store.items.first)
            var edited = original
            edited.planned = adjusted
            edited.note = "保留本地笔记"
            try store.save(edited, replacing: original, reason: "内部协调")
            try store.merge([external(planned: date, status: .dropped)], links: [signed], at: starting)
            let baseline = try Data(contentsOf: file)
            let reopened = PlanStore(home: home)
            let filter = PlanFilter(scope: .day, focus: adjusted)
            let hidden = try PlanProjection.make(items: reopened.items, preferences: reopened.preferences, filter: filter)
            #expect(hidden.rows.isEmpty && hidden.hiddenCancelled == 1)
            #expect(try Data(contentsOf: file) == baseline)
            try reopened.merge([external(planned: date)], links: [signed], at: starting)
            let shown = try PlanProjection.make(items: reopened.items, preferences: reopened.preferences, filter: filter)
            try #require(shown.rows.count == 1)
            let restored = shown.rows[0]
            #expect(restored.id == original.id && restored.status == .todo && restored.key == signed.key)
            #expect(restored.planned == adjusted && restored.note == edited.note && restored.moves.count == 1)
        }
    }

    @Test func remoteDatesCanBeAssignedAndRemovedWithNoFictitiousCompletionTime() throws {
        try isolated { store, _, _ in
            let anchor = Clipping(id: UUID(), key: key, sourceID: nil, documentTitle: "检索",
                                  libraryName: "研发库", sourceName: nil, locator: nil,
                                  quote: "测试", note: "", offset: 0, created: starting, modified: starting)
            let links = [link(anchor: anchor)]
            try store.merge([external()], links: links, at: starting)
            let planned = external(planned: starting, status: .completed)
            try store.merge([planned], links: links, at: starting)
            let scheduled = try #require(store.items.first)
            let first = try day(0)
            #expect(scheduled.status == .done && scheduled.completed == nil)
            #expect(scheduled.original == first && scheduled.planned == first && scheduled.moves.isEmpty)
            #expect(scheduled.libraryName == anchor.libraryName && scheduled.anchor == anchor)
            try store.merge([external()], links: [], at: starting)
            let unscheduled = try #require(store.items.first)
            #expect(unscheduled.anchor == nil && unscheduled.key == nil && unscheduled.libraryName == nil)
            #expect(unscheduled.original == first && unscheduled.planned == nil && unscheduled.moves.count == 1)
        }
    }

    @Test func malformedBatchCannotInvalidateExistingTasksOrAdvanceSyncTime() throws {
        try isolated { store, _, file in
            let records = [external()]
            try store.merge(records, links: [], at: starting)
            let before = try Data(contentsOf: file)
            let snapshot = store.items
            let next = try day(3)
            let invalid = [records + records, [external("换行\n任务")], [external(status: .missing)],
                           [external(id: "../escape")], [external(planned: Date(timeIntervalSince1970: .nan))],
                           Array(repeating: external(), count: PlanPolicy.maxRemote + 1)]
            for rows in invalid {
                #expect(throws: Problem.self) { try store.merge(rows, links: [], at: next) }
            }
            #expect(throws: Problem.self) { try store.merge(records, links: [link(), link()], at: next) }
            #expect(throws: Problem.self) { try store.merge([], links: [], at: day(-1)) }
            #expect(throws: Problem.self) { try store.configure(.init(pinned: ["same"], hidden: ["same"])) }
            #expect(store.lastSync == starting && store.items == snapshot)
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test func reopeningPlannerPreservesActiveRefreshOnlyWhileDiskIsUnchanged() throws {
        try isolated { store, home, _ in
            let empty = store.generation
            store.reload()
            try store.checkRevision(empty)
            try store.merge([external()], links: [], at: starting)
            let open = store.generation
            store.reload()
            try store.checkRevision(open)
            let other = PlanStore(home: home)
            try other.merge([external("已改名")], links: [], at: day(1))
            #expect(throws: Problem.self) { try store.checkRevision(open) }
            store.reload()
            #expect(store.generation != open && store.items == other.items)
        }
    }

    @Test func conflictingWriterAndDamagedFileNeverOverwriteTheLastGoodSnapshot() throws {
        try isolated { store, home, file in
            let other = PlanStore(home: home)
            try store.save(PlanItem(title: "原始版本"), replacing: nil)
            let good = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try other.save(PlanItem(title: "旧窗口"), replacing: nil) }
            #expect(other.items.isEmpty)
            other.reload()
            #expect(other.items == store.items)
            let fd = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: Problem.self) { try other.clearRemote() }
            try #require(flock(fd, LOCK_UN) == 0)
            #expect(try Data(contentsOf: file) == good)
            let dictionary = try #require(JSONSerialization.jsonObject(with: good) as? [String: Any])
            var bad = dictionary
            bad["schema"] = Config.schema + 1
            var repeated = dictionary
            repeated["items"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(store.items + store.items))
            let samples = try [Data(), Data("[".utf8), JSONSerialization.data(withJSONObject: bad),
                               JSONSerialization.data(withJSONObject: repeated)]
            for sample in samples {
                try sample.write(to: file)
                other.reload()
                #expect(other.issue != nil && other.items == store.items)
                #expect(throws: Problem.self) { try other.save(PlanItem(title: "保护"), replacing: nil) }
                #expect(try Data(contentsOf: file) == sample)
            }
            try good.write(to: file)
            let alias = home.appending(path: "alias")
            try FileManager.default.linkItem(at: file, to: alias)
            #expect(PlanStore(home: home).issue != nil)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: alias)
            #expect(throws: Problem.self) { try store.clearRemote() }
            #expect(try Data(contentsOf: alias) == good)
        }
    }
}
