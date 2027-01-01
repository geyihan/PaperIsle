import Foundation
import IsleCore
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("OmniFocus 父任务与重复实例的单次写回")
struct OmniSeriesCompletionTests {
    enum OccurrenceRevision: CaseIterable, Sendable {
        case current, sourceOlder, sourceMissing, historyOlder
    }

    private enum Fixture {
        typealias Row = [String: Any]
        static let root = "root", child = "child", independent = "independent"
        static let suffix = ".0", history = root + suffix
        static let planned: Int64 = 1_800_000_000_000
        static let earlier: Int64 = 1_800_000_100_000
        static let completed: Int64 = 1_800_000_200_000
        static let reopened: Int64 = 1_800_000_300_000
        static let following: Int64 = 1_800_086_400_000
        static let localDay: Int64 = 1_800_172_800_000
        static let note = "本机备注", reason = "调整本次排期"
        static let millisecondsPerSecond: TimeInterval = 1_000
        static let enabled: ExtensionPreferences = {
            var result = ExtensionPreferences()
            result.set(.omniFocus, enabled: true)
            return result
        }()

        static func instant(_ value: Int64) -> Date {
            Date(timeIntervalSince1970: TimeInterval(value) / millisecondsPerSecond)
        }

        static func snapshot(group: Bool, repeating: Bool, done: Bool = false,
                             historyDate: Int64 = planned, includeHistory: Bool = true,
                             modification: Int64? = nil, occurrenceRevision: OccurrenceRevision = .current) throws -> Data {
            var rows = [Row]()
            func append(_ id: String, past: Bool, finished: Int64?) {
                let occurrence = past ? suffix : ""
                let revision = modification ?? (done ? completed : earlier)
                var metadata: Row = ["past": past, "repeating": id == root && repeating, "modified": revision]
                if id == root, repeating, done {
                    switch (occurrenceRevision, past) {
                    case (.sourceOlder, false), (.historyOlder, true):
                        metadata["modified"] = earlier - Int64(OmniWritePolicy.one)
                    case (.sourceMissing, false):
                        metadata["modified"] = NSNull()
                    default: break
                    }
                }
                var row: Row = [
                    "id": id + occurrence, "title": id, "displayOnly": false, "completionState": metadata,
                    "project": NSNull(), "parentID": NSNull(), "tags": [], "due": NSNull(),
                    "planned": NSNull(), "completed": NSNull(),
                    "status": (finished == nil ? TaskLinkStatus.open : .completed).rawValue
                ]
                if id == root { row["planned"] = past ? historyDate : (repeating && done ? following : planned) }
                else { row["parentID"] = root + occurrence }
                if let finished { row["completed"] = finished }
                rows.append(row)
            }
            // Simulate OmniFocus advancing the original task and returning a
            // distinct historical copy. The completed copy can appear first.
            if repeating && done && includeHistory {
                append(root, past: true, finished: completed)
                if group { append(child, past: true, finished: completed) }
            }
            let finished = !repeating && done ? completed : nil
            append(root, past: false, finished: finished)
            if group {
                append(child, past: false, finished: finished)
                if !repeating { append(independent, past: false, finished: earlier) }
            }
            let response: Row = [
                "folderCount": Int.zero, "folders": [], "projectCount": Int.zero, "projects": [],
                "tagCount": Int.zero, "tags": [], "count": rows.count, "items": rows
            ]
            return try JSONSerialization.data(withJSONObject: response)
        }
    }

    @MainActor private final class Driver {
        private let sent = OSAllocatedUnfairLock(initialState: [Data]())
        private let readCount = OSAllocatedUnfairLock(initialState: Int.zero)
        var writes: [Data] { sent.withLock { $0 } }
        var reads: Int { readCount.withLock { $0 } }
        let store: PlanStore
        let service = OmniWriteback()
        let sync = OmniRefreshController { _ in throw Problem("不应触发计划刷新") }
        let group: Bool
        let repeating: Bool

        init(home: URL, group: Bool, repeating: Bool) {
            self.group = group
            self.repeating = repeating
            store = PlanStore(home: home)
            sync.configure(Fixture.enabled, foreground: true, blocked: false)
        }

        func task(_ id: String) throws -> PlanItem {
            try #require(store.items.first { $0.remoteID == id && !$0.missing })
        }

        func toggle(_ item: PlanItem, receiptID: String = Fixture.root,
                    omitHistory: Bool = false, staleReopen: Bool = false,
                    occurrenceRevision: OccurrenceRevision = .current) async throws -> OmniWriteback.Outcome {
            var receipt = ["id": receiptID]
            if repeating { receipt["occurrenceID"] = Fixture.history }
            let reply = try JSONEncoder().encode(receipt)
            // A fresh reopen and a stale pre-completion replica both look open.
            let reopening = item.status == .done
            let snapshot = try Fixture.snapshot(group: group, repeating: repeating,
                                                done: !omitHistory && !reopening,
                                                modification: reopening && !staleReopen ? Fixture.reopened : nil,
                                                occurrenceRevision: occurrenceRevision)
            let writer = OmniTaskWriter { [sent] bytes in
                sent.withLock { $0.append(bytes) }
                return reply
            }
            let reader = OmniPlanReader { [readCount] in
                readCount.withLock { $0 += 1 }
                return snapshot
            }
            return try await service.toggleCompletion(item, store: store, preferences: { Fixture.enabled },
                                                      sync: sync, writer: writer, reader: reader, links: { [] })
        }
    }

    private func isolated(group: Bool, repeating: Bool, _ run: (Driver) async throws -> Void) async throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        let driver = Driver(home: home, group: group, repeating: repeating)
        defer { driver.sync.stop() }
        let initial = try await OmniPlanReader { try Fixture.snapshot(group: group, repeating: repeating) }.readSnapshot()
        try driver.store.mergeSnapshot(initial, links: [])
        try await run(driver)
        #expect(driver.service.pendingCompletion == nil && !driver.service.busy)
        let reopened = PlanStore(home: home)
        #expect(reopened.issue == nil && reopened.catalog == driver.store.catalog)
    }

    @Test("仅提交父任务，重开后保留独立完成的子任务并还原继承状态")
    func completeAndReopenGroup() async throws {
        try await isolated(group: true, repeating: false) { driver in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            for done in [true, false] {
                let parent = try driver.task(Fixture.root)
                guard case .saved(let saved) = try await driver.toggle(parent) else {
                    throw Problem("父任务状态未核实")
                }
                #expect(saved.id == parent.id && saved.status == (done ? .done : .todo))
                let inherited = try driver.task(Fixture.child)
                #expect(inherited.status == saved.status)
                #expect(inherited.completed == (done ? Fixture.instant(Fixture.completed) : nil))
                let earlier = try driver.task(Fixture.independent)
                #expect(earlier.status == .done && earlier.completed == Fixture.instant(Fixture.earlier))
                let data = try #require(driver.writes.last)
                let change = try decoder.decode(OmniTaskChange.self, from: data)
                #expect(change.id == Fixture.root && change.after.completed == done)
                #expect(!driver.sync.requiresRefresh)
            }
            #expect(driver.writes.count == 2 && driver.reads == 2)
        }
    }

    @Test("重开父任务时收到完成前的旧副本，保留已核实的父子状态")
    func staleGroupReopen() async throws {
        try await isolated(group: true, repeating: false) { driver in
            let original = try driver.task(Fixture.root)
            guard case .saved(let parent) = try await driver.toggle(original) else { throw PlanPolicy.invalid }
            let version = driver.store.generation
            let completed = driver.store.items
            let attempts = driver.writes.count
            guard case .needsRefresh = try await driver.toggle(parent, staleReopen: true) else {
                throw PlanPolicy.invalid
            }
            try driver.store.checkRevision(version)
            #expect(driver.store.items == completed && driver.sync.requiresRefresh)
            #expect(driver.writes.count == driver.reads && driver.writes.count == attempts + OmniWritePolicy.one)
        }
    }

    @Test("重复任务和重复父任务只完成本次，下一次仍待办，历史实例不能重开", arguments: [false, true])
    func completeOccurrence(group: Bool) async throws {
        try await isolated(group: group, repeating: true) { driver in
            let original = try driver.task(Fixture.root)
            guard case .saved(let saved) = try await driver.toggle(original) else {
                throw Problem("未能核实已完成的重复实例")
            }
            let next = try driver.task(Fixture.root)
            #expect(next.status == .todo && next.id == original.id)
            #expect(next.planned == PlanPolicy.calendar.startOfDay(for: Fixture.instant(Fixture.following)))
            #expect(next.original == next.planned && next.moves.isEmpty)
            #expect(saved.remoteID == Fixture.history && saved.status == .done)
            #expect(saved.completed == Fixture.instant(Fixture.completed))
            await #expect(throws: Problem.self) { try await driver.toggle(saved) }
            if group {
                let pastChild = try driver.task(Fixture.child + Fixture.suffix)
                let nextChild = try driver.task(Fixture.child)
                #expect(pastChild.status == .done && nextChild.status == .todo)
                #expect(driver.store.catalog?.parents[Fixture.child + Fixture.suffix] == Fixture.history)
                await #expect(throws: Problem.self) { try await driver.toggle(pastChild) }
            }
            #expect(driver.writes.count == 1 && driver.reads == 1 && !driver.sync.requiresRefresh)
        }
    }

    @Test("重复任务完成后核对原标识修订，独立历史副本不沿用原任务的时间下限", arguments: OccurrenceRevision.allCases)
    func occurrenceSourceReadback(_ revision: OccurrenceRevision) async throws {
        try await isolated(group: false, repeating: true) { driver in
            let original = try driver.task(Fixture.root)
            let store = driver.store
            let file = store.reportHome.appending(path: PlanArchivePolicy.file)
            let baseline = try Data(contentsOf: file)
            let version = store.generation
            let catalog = store.catalog
            let outcome = try await driver.toggle(original, occurrenceRevision: revision)
            #expect(driver.writes.count == OmniWritePolicy.one && driver.reads == OmniWritePolicy.one)
            switch revision {
            case .sourceOlder, .sourceMissing:
                guard case .needsRefresh(let reason) = outcome else { throw PlanPolicy.invalid }
                #expect(reason == OmniWritePolicy.reconcile && driver.sync.requiresRefresh && driver.sync.paused)
                #expect(store.items == [original] && store.catalog == catalog)
                try store.checkRevision(version)
                #expect(try Data(contentsOf: file) == baseline)
                #expect(throws: Problem.self) { try driver.sync.beginWrite(.editor) }
            case .current, .historyOlder:
                guard case .saved(let saved) = outcome else { throw PlanPolicy.invalid }
                #expect(saved.remoteID == Fixture.history && saved.status == .done)
                #expect(store.catalog?.completionStates?[Fixture.root]?.modified == Fixture.completed)
                #expect(!driver.sync.requiresRefresh)
                #expect(PlanStore(home: store.reportHome).items == store.items)
            }
        }
    }

    @Test("重复父子任务保留本次本机排期和改期历史，下一次独立起算，重读不再迁移")
    func occurrenceKeepsPriorSchedule() async throws {
        try await isolated(group: true, repeating: true) { driver in
            var prior = [String: PlanItem]()
            for id in [Fixture.root, Fixture.child] {
                var original = try driver.task(id)
                if original.planned == nil {
                    var scheduled = original
                    scheduled.planned = Fixture.instant(Fixture.planned)
                    try driver.store.save(scheduled, replacing: original)
                    original = try driver.task(id)
                }
                var changed = original
                changed.planned = Fixture.instant(Fixture.localDay)
                changed.note = Fixture.note
                try driver.store.save(changed, replacing: original, reason: Fixture.reason)
                prior[id] = try driver.task(id)
            }
            let parent = try driver.task(Fixture.root)
            guard case .saved = try await driver.toggle(parent) else { throw Problem("重复任务回读失败") }
            for (id, original) in prior {
                let past = try driver.task(id + Fixture.suffix)
                let next = try driver.task(id)
                #expect(past.original == original.original && past.planned == original.planned)
                #expect(!past.moves.isEmpty && past.moves == original.moves)
                #expect(past.note.isEmpty && past.id != original.id)
                #expect(next.id == original.id && next.note == Fixture.note)
                #expect(past.reviewIdentity == original.reviewIdentity)
                #expect(next.reviewIdentity != original.reviewIdentity)
                #expect(next.moves.isEmpty && next.original == next.planned && next.planned == next.remotePlan)
            }
            let merged = driver.store.items
            let same = try await OmniPlanReader {
                try Fixture.snapshot(group: true, repeating: true, done: true)
            }.readSnapshot()
            try driver.store.mergeSnapshot(same, links: [])
            #expect(driver.store.items == merged)
        }
    }

    @Test("单纯改期或补回其他日期的历史副本不重置原计划", arguments: [false, true])
    func unrelatedHistoryDoesNotResetSchedule(includeHistory: Bool) async throws {
        try await isolated(group: false, repeating: true) { driver in
            let previous = try driver.task(Fixture.root)
            let changed = try await OmniPlanReader {
                try Fixture.snapshot(group: false, repeating: true, done: true,
                                     historyDate: Fixture.localDay, includeHistory: includeHistory)
            }.readSnapshot()
            try driver.store.mergeSnapshot(changed, links: [])
            let current = try driver.task(Fixture.root)
            #expect(current.original == previous.original && current.planned != previous.planned)
            #expect(current.moves.count == 1 && current.moves.first?.reason == PlanArchivePolicy.remoteMove)
        }
    }

    @Test("错误回执或缺少历史实例的回读都不能被当作本次已核实", arguments: [false, true])
    func uncertainOccurrence(wrongReceipt: Bool) async throws {
        try await isolated(group: false, repeating: true) { driver in
            let original = try driver.task(Fixture.root)
            let result = try await driver.toggle(original, receiptID: wrongReceipt ? Fixture.child : Fixture.root,
                                                 omitHistory: !wrongReceipt)
            guard case .needsRefresh = result else { throw Problem("不完整的重复任务结果误报成功") }
            #expect(driver.sync.requiresRefresh)
            let current = try driver.task(Fixture.root)
            await #expect(throws: Problem.self) { try await driver.toggle(current) }
            #expect(driver.writes.count == 1 && driver.reads == (wrongReceipt ? 0 : 1))
        }
    }
}
