import Darwin
import Foundation
import OSLog
import IsleCore

/// Records tool decisions, never caller-provided arguments, names or credentials.
package enum MCPAudit {
    package enum Outcome: String, Codable, Sendable {
        case allowed, denied, failed, cancelled
    }

    package struct Event: Codable, Identifiable, Sendable, Equatable {
        package let id: UUID
        package let date: Date
        package let clientID: UUID?
        package let tool: String
        package let outcome: Outcome

        fileprivate var valid: Bool {
            guard date.timeIntervalSince1970 > 0, date < .distantFuture,
                  clientID != nil || outcome != .allowed else { return false }
            return Rule.tools.contains(tool) ||
                (tool == Rule.unknown && outcome == .denied)
        }
    }

    enum Rule {
        static let directory = "MCPAudit", file = "events.json", staging = ".pending-"
        static let planFile = "plan-events.json", noteFile = "note-events.json"
        static let maxEvents = 200, maxBytes = 64 * 1024
        static let unknown = "unknown"
        static let tools = MCPContract.tools.union(MCPContract.planTools).union(MCPContract.noteTools)
        static let toolBytes = tools.map(\.utf8.count).max() ?? .zero
        static let openDirectory = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        static let read = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        static let create = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
        static let directoryMode = mode_t(S_IRWXU), fileMode = mode_t(S_IRUSR | S_IWUSR)
        static let modeMask = mode_t(S_IRWXU | S_IRWXG | S_IRWXO | S_ISUID | S_ISGID | S_ISVTX)
        static let writableByOthers = mode_t(S_IWGRP | S_IWOTH)
        static let lockBudget = Duration.milliseconds(500)
        static let retryMicros: useconds_t = 2_000
        static let unavailable = Problem("本机 MCP 访问记录不可用，请检查目录权限、磁盘空间或稍后重试。")
        static let log = Logger(subsystem: Policy.subsystem, category: "mcp-audit")
    }

    private static func store() throws -> Store {
        try Store(home: MCPAccess.home(override: ProcessInfo.processInfo.environment[Policy.homeOverride]))
    }

    package static func record(clientID: UUID?, tool: String, outcome: Outcome) throws {
        try store().record(clientID: clientID, tool: tool, outcome: outcome)
    }

    package static func recent() throws -> [Event] { try store().recent() }

    struct Store: Sendable {
        let home: URL
        private let plan: Bool
        private let note: Bool
        private var filename: String { note ? Rule.noteFile : (plan ? Rule.planFile : Rule.file) }

        init(home: URL, plan: Bool = false, note: Bool = false) {
            self.home = home
            self.plan = plan
            self.note = note
        }

        private typealias Identity = LibraryFiles.Identity

        func record(clientID: UUID?, tool: String, outcome: Outcome) throws {
            let bounded = tool.utf8.count <= Rule.toolBytes
            let isPlan = bounded && MCPContract.planTools.contains(tool)
            let isNote = bounded && MCPContract.noteTools.contains(tool)
            let known = bounded && Rule.tools.contains(tool)
            let event = Event(id: UUID(), date: Date(), clientID: clientID,
                              tool: known ? tool : Rule.unknown, outcome: outcome)
            guard event.valid else { throw Rule.unavailable }
            // Keep older helpers' histories readable when new tools are used.
            _ = try Store(home: home, plan: isPlan, note: isNote).transaction(adding: event)
        }

        func recent() throws -> [Event] {
            let documents = try Store(home: home).transaction(adding: nil)
            let plans = try Store(home: home, plan: true).transaction(adding: nil)
            let notes = try Store(home: home, note: true).transaction(adding: nil)
            guard !plans.isEmpty || !notes.isEmpty else { return documents }
            let combined = documents + plans + notes
            guard Set(combined.map(\.id)).count == combined.count else { throw Rule.unavailable }
            return Array(combined.sorted { $0.date > $1.date }.prefix(Rule.maxEvents))
        }

        // This separate directory lock serializes replacements across helpers
        // without blocking changes to the grant registry. Never create the app home.
        private func transaction(adding event: Event?) throws -> [Event] {
            do {
                let path = try MCPAccess.direct(home)
                let root = open(path, Rule.openDirectory)
                if root < 0, errno == ENOENT, event == nil { return [] }
                guard root >= 0 else { throw Rule.unavailable }
                defer { close(root) }
                var info = stat(), volume = statfs()
                guard fstat(root, &info) == 0, info.st_uid == geteuid(),
                      info.st_mode & Rule.writableByOthers == 0,
                      fstatfs(root, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
                    throw Rule.unavailable
                }
                if event != nil, mkdirat(root, Rule.directory, Rule.directoryMode) != 0, errno != EEXIST {
                    throw Rule.unavailable
                }
                let dir = openat(root, Rule.directory, Rule.openDirectory)
                if dir < 0, errno == ENOENT, event == nil { return [] }
                guard dir >= 0 else { throw Rule.unavailable }
                defer { close(dir) }
                let mode = event == nil ? LOCK_SH : LOCK_EX
                let deadline = ContinuousClock.now + Rule.lockBudget
                while flock(dir, mode | LOCK_NB) != 0 {
                    guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else { throw Rule.unavailable }
                    usleep(Rule.retryMicros)
                }
                defer { _ = flock(dir, LOCK_UN) }
                func verify() throws {
                    let current = open(path, Rule.openDirectory)
                    guard current >= 0 else { throw Rule.unavailable }
                    defer { close(current) }
                    guard try Identity.file(current) == Identity.file(root),
                          fstat(dir, &info) == 0, info.st_uid == geteuid(),
                          info.st_mode & Rule.modeMask == Rule.directoryMode,
                          Identity(info).matches(root, name: Rule.directory) else { throw Rule.unavailable }
                }
                try verify()
                let original = try stamp(dir)
                var events = try original.map { try read(dir, expected: $0) } ?? []
                if let event {
                    events.insert(event, at: .zero)
                    if events.count > Rule.maxEvents { events.removeLast() }
                    try publish(events, in: dir, previous: original, verify: verify)
                } else {
                    try verify()
                    guard try stamp(dir) == original else { throw Rule.unavailable }
                }
                return events
            } catch {
                Rule.log.error("MCP audit transaction failed, writing=\(event != nil)")
                throw Rule.unavailable
            }
        }

        private struct Stamp: Equatable {
            let id: Identity
            let size: Int
            let seconds: Int
            let nanos: Int

            init(_ info: stat) throws {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
                      info.st_mode & Rule.modeMask == Rule.fileMode,
                      info.st_size > 0, info.st_size <= Rule.maxBytes else { throw Rule.unavailable }
                id = Identity(info)
                size = Int(info.st_size)
                seconds = info.st_ctimespec.tv_sec
                nanos = info.st_ctimespec.tv_nsec
            }
        }

        private func stamp(_ dir: Int32) throws -> Stamp? {
            var info = stat()
            if fstatat(dir, filename, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw Rule.unavailable }
                return nil
            }
            return try Stamp(info)
        }

        private func encode(_ events: [Event]) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(events)
        }

        private func read(_ dir: Int32, expected: Stamp) throws -> [Event] {
            let fd = openat(dir, filename, Rule.read)
            guard fd >= 0 else { throw Rule.unavailable }
            defer { close(fd) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var info = stat()
            guard fstat(fd, &info) == 0, try Stamp(info) == expected,
                  let data = try handle.read(upToCount: expected.size + 1), data.count == expected.size else {
                throw Rule.unavailable
            }
            let events = try JSONDecoder().decode([Event].self, from: data)
            // Reject unknown/duplicate fields instead of silently retaining private data.
            guard events.count <= Rule.maxEvents, events.allSatisfy(\.valid),
                  events.allSatisfy({ MCPContract.planTools.contains($0.tool) == plan }),
                  events.allSatisfy({ MCPContract.noteTools.contains($0.tool) == note }),
                  Set(events.map(\.id)).count == events.count, try encode(events) == data else {
                throw Rule.unavailable
            }
            return events
        }

        private func publish(_ events: [Event], in dir: Int32, previous: Stamp?, verify: () throws -> Void) throws {
            let data = try encode(events)
            guard data.count <= Rule.maxBytes else { throw Rule.unavailable }
            let temporary = Rule.staging + UUID().uuidString
            let fd = openat(dir, temporary, Rule.create, Rule.fileMode)
            guard fd >= 0 else { throw Rule.unavailable }
            defer { close(fd) }
            let id = try Identity.file(fd)
            var committed = false
            defer { if !committed, id.matches(dir, name: temporary) { _ = unlinkat(dir, temporary, 0) } }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try verify()
            var info = stat()
            let flags = previous == nil ? UInt32(RENAME_EXCL) : 0
            guard fstat(fd, &info) == 0, try Stamp(info).size == data.count,
                  id.matches(dir, name: temporary), try stamp(dir) == previous,
                  renameatx_np(dir, temporary, dir, filename, flags) == 0 else { throw Rule.unavailable }
            committed = true
        }
    }
}
