import Foundation
import IsleCore
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("OmniFocus 直接勾选与重新打开")
struct OmniCompletionTests {
    private enum Sample {
        static let group = "group", leaf = "leaf", dropped = "dropped", protected = "protected"
        static let project = "delivery", tag = "check", note = "仅本机可见"
        static let planned = Date(timeIntervalSince1970: 1_800_000_000.75)
        static let due = Date(timeIntervalSince1970: 1_800_086_400)
        static let finished = Date(timeIntervalSince1970: 1_800_001_234)
        static let repeating = Data(#"{"failure":"repeating"}"#.utf8)
        static let milliseconds = 1_000.0
        static let timeoutSeconds = 5
        static let enabled: ExtensionPreferences = {
            var value = ExtensionPreferences()
            value.set(.omniFocus, enabled: true)
            return value
        }()

        static func snapshot(done: Bool = false) throws -> Data {
            typealias Row = [String: Any]
            let projects: [Row] = [["id": project, "name": project, "folderID": NSNull()]]
            let tags: [Row] = [["id": tag, "path": [tag]]]
            let tasks: [Row] = [group, leaf, dropped, protected].map { id in
                let status: TaskLinkStatus = id == dropped ? .dropped : (id == leaf && done ? .completed : .open)
                var row: Row = ["id": id, "title": id, "status": status.rawValue,
                                "project": ["id": project, "path": [project]], "parentID": NSNull(),
                                "displayOnly": id == protected, "tags": [], "completed": NSNull(),
                                "planned": NSNull(), "due": NSNull()]
                if id == leaf {
                    row["parentID"] = group
                    row["tags"] = tags
                    row["planned"] = planned.timeIntervalSince1970 * milliseconds
                    row["due"] = due.timeIntervalSince1970 * milliseconds
                    if done { row["completed"] = finished.timeIntervalSince1970 * milliseconds }
                }
                return row
            }
            let response: Row = ["folderCount": Int.zero, "folders": [], "projects": projects,
                                 "projectCount": projects.count, "tags": tags, "tagCount": tags.count,
                                 "items": tasks, "count": tasks.count]
            return try JSONSerialization.data(withJSONObject: response)
        }
    }

    @MainActor private final class Driver {
        private let history = OSAllocatedUnfairLock(initialState: [Data]())
        private let readCount = OSAllocatedUnfairLock(initialState: Int.zero)
        var writes: [Data] { history.withLock { $0 } }
        var reads: Int { readCount.withLock { $0 } }
        let home: URL
        let store: PlanStore
        let service = OmniWriteback()
        let sync: OmniRefreshController

        init(home: URL, holdRead: AsyncStream<Void>?) {
            self.home = home
            store = PlanStore(home: home)
            sync = OmniRefreshController { _ in
                if let holdRead { for await _ in holdRead { break } }
                return .init(tasks: .zero, projects: .zero, folders: .zero)
            }
            sync.configure(Sample.enabled, foreground: false, blocked: false)
        }

        func item(_ remote: String = Sample.leaf) throws -> PlanItem {
            try #require(store.items.first { $0.remoteID == remote })
        }

        func toggle(_ item: PlanItem, preferences: ExtensionPreferences = Sample.enabled,
                    reply: Data? = nil, snapshot: Data? = nil,
                    holdWrite: DispatchSemaphore? = nil) async throws -> OmniWriteback.Outcome {
            let writer = OmniTaskWriter { [history] bytes in
                history.withLock { $0.append(bytes) }
                if let holdWrite, holdWrite.wait(timeout: .now() + .seconds(Sample.timeoutSeconds)) == .timedOut {
                    throw Problem("模拟写入未释放")
                }
                if let reply { return reply }
                return try JSONEncoder().encode(["id": Sample.leaf])
            }
            let reader = OmniPlanReader { [readCount] in
                readCount.withLock { $0 += 1 }
                if let snapshot { return snapshot }
                return try Sample.snapshot(done: item.status != .done)
            }
            return try await service.toggleCompletion(item, store: store, preferences: { preferences },
                                                      sync: sync, writer: writer, reader: reader, links: { [] })
        }
    }

    private func isolated(holdRead: AsyncStream<Void>? = nil, _ body: (Driver) async throws -> Void) async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        let driver = Driver(home: home, holdRead: holdRead)
        defer { driver.sync.stop() }
        let initial = try await OmniPlanReader { try Sample.snapshot() }.readSnapshot()
        try driver.store.mergeSnapshot(initial, links: [])
        try await body(driver)
        #expect(driver.service.pendingCompletion == nil)
        #expect(!driver.service.busy)
    }

    @Test func completionAndReopenOnlyChangeCompletionAndKeepLocalOverrides() async throws {
        try await isolated { driver in
            let original = try driver.item()
            var local = original
            local.planned = PlanPolicy.calendar.startOfDay(for: Sample.due)
            local.note = Sample.note
            try driver.store.save(local, replacing: original, reason: Sample.note)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            for done in [true, false] {
                let current = try driver.item()
                let access = OmniCompletionAccess(enabled: true, catalog: driver.store.catalog)
                #expect(access.allows(current))
                let result = try await driver.toggle(current)
                guard case .saved(let saved) = result else { throw Problem("勾选状态未核实") }
                #expect(try driver.item() == saved)
                #expect(saved.status == (done ? .done : .todo))
                #expect(saved.completed == (done ? Sample.finished : nil))
                #expect(saved.id == original.id && saved.note == Sample.note)
                #expect(saved.planned == local.planned && saved.remotePlan == original.remotePlan)
                #expect(saved.moves == current.moves)
                #expect(!driver.sync.requiresRefresh)
                let data = try #require(driver.writes.last)
                let change = try decoder.decode(OmniTaskChange.self, from: data)
                #expect(change.id == Sample.leaf && change.note == nil)
                var expected = OmniTaskValues(title: Sample.leaf, projectID: Sample.project, parentID: Sample.group,
                                              tagIDs: [Sample.tag], planned: Sample.planned, due: Sample.due,
                                              completed: !done)
                #expect(change.before == expected)
                expected.completed = done
                #expect(change.after == expected)
            }
            #expect(driver.writes.count == 2 && driver.reads == 2)
        }
    }

    @Test func localGroupDroppedMissingAndProtectedRowsCannotWrite() async throws {
        try await isolated { driver in
            let access = OmniCompletionAccess(enabled: true, catalog: driver.store.catalog)
            let local = PlanItem(title: Sample.note)
            try driver.store.save(local, replacing: nil)
            var missing = try driver.item()
            missing.missing = true
            for item in try [local, missing, driver.item(Sample.group), driver.item(Sample.dropped),
                             driver.item(Sample.protected)] {
                #expect(!access.allows(item))
                await #expect(throws: Problem.self) { try await driver.toggle(item) }
            }
            let leaf = try driver.item()
            var legacy = try #require(driver.store.catalog)
            legacy.plannedDates = nil
            #expect(!OmniCompletionAccess(enabled: true, catalog: legacy).allows(leaf))
            #expect(!OmniCompletionAccess.disabled.allows(leaf))
            await #expect(throws: Problem.self) { try await driver.toggle(leaf, preferences: .init()) }
            #expect(driver.writes.isEmpty && driver.reads == .zero)
        }
    }

    @Test func staleRowAndChangedArchiveAreRejectedBeforeSubmitting() async throws {
        try await isolated { driver in
            let stale = try driver.item()
            var updated = stale
            updated.note = Sample.note
            try driver.store.save(updated, replacing: stale)
            await #expect(throws: Problem.self) { try await driver.toggle(stale) }
            let current = try driver.item()
            let other = PlanStore(home: driver.home)
            try other.save(PlanItem(title: Sample.note), replacing: nil)
            await #expect(throws: Problem.self) { try await driver.toggle(current) }
            #expect(driver.writes.isEmpty && driver.reads == .zero)
        }
    }

    @Test func pendingClickPreventsAnotherWriteUntilVerified() async throws {
        try await isolated { driver in
            let item = try driver.item()
            let gate = DispatchSemaphore(value: .zero)
            defer { gate.signal() }
            let first = Task { @MainActor in try await driver.toggle(item, holdWrite: gate) }
            // Wait only for the transport to receive the request. No refresh interval elapses.
            let deadline = ContinuousClock.now + .seconds(Sample.timeoutSeconds)
            while driver.writes.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
            #expect(driver.service.pendingCompletion == item.id)
            let access = OmniCompletionAccess(enabled: true, catalog: driver.store.catalog,
                                              pending: driver.service.pendingCompletion)
            #expect(!access.allows(item))
            #expect(access.hint(item) == OmniCompletionAccess.saving)
            driver.sync.startManual()
            #expect(driver.sync.reading == nil)
            #expect(try driver.item() == item)
            await #expect(throws: Problem.self) { try await driver.toggle(item) }
            gate.signal()
            guard case .saved = try await first.value else { throw Problem("首次写入未完成") }
            #expect(driver.writes.count == 1 && driver.reads == 1)
        }
    }

    @Test func explicitRejectionKeepsStatusAndReleasesTheWriter() async throws {
        try await isolated { driver in
            let item = try driver.item()
            await #expect(throws: TaskNotCreated.self) {
                try await driver.toggle(item, reply: Sample.repeating)
            }
            #expect(try driver.item() == item)
            #expect(driver.writes.count == 1 && driver.reads == .zero)
            #expect(!driver.sync.requiresRefresh)
            driver.sync.startManual()
            #expect(driver.sync.reading == .manual)
        }
    }

    @Test func readingSnapshotExcludesCompletion() async throws {
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        try await isolated(holdRead: gate.stream) { driver in
            let item = try driver.item()
            driver.sync.startManual()
            #expect(driver.sync.reading == .manual)
            await #expect(throws: Problem.self) { try await driver.toggle(item) }
            #expect(driver.writes.isEmpty && driver.reads == .zero)
        }
    }

    @Test func lostReceiptFailedReadOrConflictingStatusPreventRetry() async throws {
        enum Failure: CaseIterable { case lostReceipt, unreadable, unchanged }
        for failure in Failure.allCases {
            try await isolated { driver in
                let item = try driver.item()
                let reply = failure == .lostReceipt ? Data() : nil
                let snapshot = failure == .unreadable ? Data() : try Sample.snapshot()
                let result = try await driver.toggle(item, reply: reply, snapshot: snapshot)
                guard case .needsRefresh = result else { throw Problem("未核对就确认了完成状态") }
                #expect(driver.sync.requiresRefresh)
                let current = try driver.item()
                #expect(current.status == .todo && current.completed == nil)
                let access = OmniCompletionAccess(enabled: true, catalog: driver.store.catalog,
                                                  requiresRefresh: driver.sync.requiresRefresh)
                #expect(!access.allows(current))
                await #expect(throws: Problem.self) { try await driver.toggle(current) }
                #expect(driver.writes.count == 1)
                #expect(driver.reads == (failure == .lostReceipt ? 0 : 1))
            }
        }
    }
}
