import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 中断恢复与跨进程核对")
struct OmniSyncRecoveryTests {
    private typealias Recovery = OmniSyncRecovery
    private typealias Checkpoint = OmniWriteCheckpoint
    private typealias Host = OmniActionFixture

    private enum Sample {
        static let timeout = Duration.seconds(5)
        static let millisecondsPerSecond: TimeInterval = 1_000
        enum Replacement: CaseIterable { case lock, directory, directoryWithOriginalLock }
        static let third = Host.row.replacingOccurrences(of: "item", with: "third")
        static let partial = Data(#"{"attempted":2,"applied":1}"#.utf8)
        static let broken = Data(#"{"schema":-1}"#.utf8)
        static let python = URL(fileURLWithPath: "/usr/bin/python3")
        static let probe = """
        import fcntl, sys
        with open(sys.argv[1], 'r+b') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                sys.exit(75)
        """
        static let busy: Int32 = 75
        static func task() -> PlanItem {
            PlanItem(reviewID: UUID(), title: "模拟待办", origin: .omniFocus, planned: Host.start,
                     remoteID: "syntheticTask", note: "不持久化的测试备注")
        }
    }

    private func temporaryDirectory() throws -> URL {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        return home
    }

    @MainActor private func refresh(_ controller: OmniRefreshController) async throws {
        try #require(controller.canStartManual)
        controller.startManual()
        let deadline = ContinuousClock.now + Sample.timeout
        while controller.reading != nil {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw PlanPolicy.invalid }
            await Task.yield()
        }
    }

    @MainActor @Test("批量先成功一项再中断，重启保留每项状态。读取失败后仍须手动核对")
    func batchRestart() async throws {
        try await Host.isolated([Host.row, Host.second, Sample.third]) { store, writer, _ in
            let home = store.reportHome
            let checkpoint = Checkpoint(home: home)
            #expect(try writer.inspectCheckpoint() == nil && !writer.requiresRefresh)
            let calendar = PlanPolicy.calendar
            let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Host.start)))
            let plan = try OmniBatch(choices: store.items.map { ($0, tomorrow) }, filter: PlanFilter(), store: store)
            let ids = plan.entries.map(\.id)
            let first = try #require(plan.entries.first)
            let moved = Host.row.replacingOccurrences(of: "\"planned\":\(Host.revision)",
                with: "\"planned\":\(Int64(first.desired.timeIntervalSince1970 * Sample.millisecondsPerSecond))")
            let rows = [moved, Host.second, Sample.third]
            let result = try await plan.submit(ids: Set(ids), store: store, sync: writer,
                preferences: { Host.enabled }, reader: Host.reader(rows), transport: { _ in Sample.partial }, links: { [] })
            let expected: [OmniBatch.State] = [.verified, .unknown, .untouched]
            #expect(ids.compactMap { result.states[$0] } == expected)
            let token = try #require(try checkpoint.pending())
            // A details window already using this controller must be able to
            // inspect the interruption immediately, before a restart or read.
            #expect(writer.requiresRefresh)
            let pending = try #require(try writer.inspectCheckpoint())
            #expect(pending.subjects.map(\.state) == expected)
            writer.stop()

            let local = PlanStore(home: home)
            var reads = [OmniPlanSync.Trigger]()
            let reopened = OmniRefreshController(checkpoint: checkpoint) { trigger in
                reads.append(trigger)
                guard reads.count > 1 else { throw PlanPolicy.invalid }
                return try await OmniPlanSync.run(trigger, store: local, preferences: { Host.enabled },
                                                  reader: Host.reader(rows), links: { [] })
            }
            defer { reopened.stop() }
            var options = Host.enabled
            try options.setRefresh(.five)
            reopened.configure(options, foreground: true, blocked: false)
            let detail = try #require(try reopened.inspectCheckpoint())
            #expect(detail == pending)
            #expect(detail.operation == .batch && detail.subjects.map(\.id) == ids)
            #expect(detail.subjects.map(\.state) == expected)
            #expect(try detail.matching(local.items).count == ids.count)
            #expect(reopened.paused && reopened.requiresRefresh && reads.isEmpty)
            #expect(throws: Problem.self) { try reopened.beginWrite(.editor) }
            try await refresh(reopened)
            #expect(try checkpoint.pending() == token)
            #expect(try reopened.inspectCheckpoint() == detail)
            #expect(reopened.lastRecovery == nil && reopened.requiresRefresh)
            try await refresh(reopened)
            #expect(reads == [.manual, .manual])
            #expect(reopened.lastRecovery == detail && !reopened.requiresRefresh)
            #expect(try checkpoint.pending() == nil)
            #expect(try Data(contentsOf: home.appending(path: Recovery.Policy.file)) == Recovery.Policy.empty)
            try reopened.beginWrite(.completion, operation: .completion, items: [first.item])
            #expect(reopened.lastRecovery == nil)
            reopened.endWrite()
        }
    }

    @Test("明细不包含标题、外部标识、日期或备注。按本机任务及执行实例核对")
    func exactInstanceAndMinimalStorage() throws {
        let home = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let lease = try Checkpoint(home: home).acquire()
        let token = try lease.reserve()
        let item = Sample.task()
        let record = try Recovery(token: token, operation: .edit, items: [item])
        try record.save(home: home)
        let bytes = try Data(contentsOf: home.appending(path: Recovery.Policy.file))
        let root = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(Set(root.keys) == ["id", "schema", "operation", "subjects"])
        let rows = try #require(root["subjects"] as? [[String: Any]])
        let row = try #require(rows.first)
        #expect(Set(row.keys) == ["id", "instance", "state"])
        #expect(row["id"] as? String == item.id.uuidString)
        #expect(row["instance"] as? String == item.reviewIdentity.uuidString)
        var missing = item
        missing.missing = true
        #expect(try record.matching([missing])[item.id]?.missing == true)
        var next = item
        next.reviewID = UUID()
        var history = item
        history.id = UUID()
        #expect(try record.matching([next, history]).isEmpty)
        #expect(throws: Problem.self) { try record.matching([item, item]) }
        #expect(throws: Problem.self) { try Recovery(token: token, operation: .edit, items: [missing]) }
        #expect(throws: Problem.self) { try Recovery(token: token, operation: .batch, items: [item, history]) }
        #expect(throws: Problem.self) { try Recovery(token: token, operation: .batch, items: []) }
        #expect(throws: Problem.self) { try Recovery(token: Checkpoint.Policy.ready, operation: .creation, items: []) }
        try lease.clear(token)
    }

    @MainActor @Test("旧版占位和损坏的附加明细都不能解除保护，也不阻止明确的手动核对")
    func legacyAndCorruptDetail() async throws {
        for corrupt in [false, true] {
            let home = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            let checkpoint = Checkpoint(home: home)
            let path = home.appending(path: Recovery.Policy.file)
            let token = try checkpoint.acquire().reserve()
            if corrupt { try Sample.broken.write(to: path) }
            let reader = OmniRefreshController(checkpoint: checkpoint) { _ in
                .init(tasks: .zero, projects: .zero, folders: .zero)
            }
            defer { reader.stop() }
            reader.configure(Host.enabled, foreground: true, blocked: false)
            if corrupt {
                #expect(throws: Problem.self) { try reader.inspectCheckpoint() }
            } else {
                #expect(try reader.inspectCheckpoint() == nil)
            }
            #expect(reader.requiresRefresh)
            #expect(try checkpoint.pending() == token)
            try await refresh(reader)
            #expect(!reader.requiresRefresh && reader.lastRecovery == nil)
            #expect(try checkpoint.pending() == nil)
            if corrupt { #expect(try Data(contentsOf: path) == Sample.broken) }
        }
    }

    @Test("过期批次不能回写明细、确认或清除后续批次")
    func staleToken() throws {
        let home = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let lease = try Checkpoint(home: home).acquire()
        let item = Sample.task()
        let oldToken = try lease.reserve()
        let old = try Recovery(token: oldToken, operation: .batch, items: [item])
        try old.save(home: home)
        let updated = try old.recording([item.id: .verified])
        try updated.save(home: home, replacing: old)
        #expect(throws: Problem.self) { try updated.save(home: home, replacing: old) }
        #expect(throws: Problem.self) { try old.recording([UUID(): .verified]) }
        try lease.clear(oldToken)
        let token = try lease.reserve()
        #expect(try Recovery.read(home: home, token: token) == nil)
        let current = try Recovery(token: token, operation: .creation, items: [])
        try current.save(home: home)
        #expect(throws: Problem.self) { try lease.checkBeforeDispatch(oldToken)() }
        #expect(throws: Problem.self) { try updated.save(home: home) }
        #expect(throws: Problem.self) { try updated.clear(home: home) }
        #expect(throws: Problem.self) { try lease.clear(oldToken) }
        #expect(try Recovery.read(home: home, token: token) == current)
        #expect(try lease.pending() == token)
    }

    @Test("锁文件或整个目录被替换时，即使复制相同占位也拒绝发送及确认")
    func replacedLease() throws {
        let fs = FileManager.default
        for replacement in Sample.Replacement.allCases {
            let home = try temporaryDirectory()
            let moved = home.deletingLastPathComponent().appending(path: UUID().uuidString)
            defer { try? fs.removeItem(at: home); try? fs.removeItem(at: moved) }
            let checkpoint = Checkpoint(home: home)
            let lease = try checkpoint.acquire()
            let token = try lease.reserve()
            let check = lease.checkBeforeDispatch(token)
            try check()
            if replacement != .lock {
                try fs.moveItem(at: home, to: moved)
                try fs.createDirectory(at: home, withIntermediateDirectories: false)
                try token.write(to: home.appending(path: Checkpoint.Policy.file))
                if replacement == .directoryWithOriginalLock {
                    try fs.moveItem(at: moved.appending(path: Checkpoint.Policy.lockName),
                                    to: home.appending(path: Checkpoint.Policy.lockName))
                }
            } else {
                try fs.moveItem(at: home.appending(path: Checkpoint.Policy.lockName), to: moved)
            }
            if replacement == .directoryWithOriginalLock {
                #expect(throws: Problem.self) { try checkpoint.acquire() }
            } else {
                let peer = try checkpoint.acquire()
                #expect(try peer.pending() == token)
            }
            #expect(throws: Problem.self) { try check() }
            #expect(throws: Problem.self) { try lease.pending() }
            #expect(throws: Problem.self) { try lease.clear(token) }
            #expect(try checkpoint.pending() == token)
        }
    }

    @Test("独立进程在持锁期间被拒绝，释放后可取得同一个锁")
    func independentProcess() throws {
        let home = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        func probe() throws -> Int32 {
            let process = Process()
            process.executableURL = Sample.python
            process.arguments = ["-I", "-B", "-c", Sample.probe, home.appending(path: Checkpoint.Policy.lockName).path]
            process.environment = [:]
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        do {
            let lease = try Checkpoint(home: home).acquire()
            let token = try lease.reserve()
            #expect(try probe() == Sample.busy)
            try lease.clear(token)
        }
        #expect(try probe() == .zero)
    }
}
