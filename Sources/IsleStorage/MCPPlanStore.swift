import Darwin
import Foundation
import IsleCore
import OSLog

extension MCPAccess {
    /// A preview pins both files. Keep a zero-length, data-free marker on
    /// revocation so a preview taken before the first grant cannot resurrect it.
    package struct PlanSlot: Equatable, Sendable {
        fileprivate let client: UUID
        fileprivate let revision: UUID
        let file: PlanFile.Stamp?
        fileprivate let source: PlanFile.Stamp?

        package var hasRecord: Bool { (file?.bytes ?? 0) > 0 }
        package var hasSource: Bool { source != nil }
    }

    enum PlanFile {
        static let maxBytes = 8 * Policy.mebibyte
        static let stale = Problem("计划来源或授权已变化，请重新预览。")
        static let invalid = Problem("计划快照不可用，请撤回后重新授权。")
        static let failed = Problem("无法安全保存本机计划授权。")
        static let full = Problem("计划快照超过上限，请缩小项目范围。")
        static let log = Logger(subsystem: Policy.subsystem, category: "mcp-plan")
        private static let digestSize = LibraryFormat.sha(Data()).utf8.count

        static func name(_ client: UUID) -> String { "mcp-plan-" + client.uuidString + ".snapshot" }

        struct Identity: Equatable, Sendable, Codable {
            let device: dev_t
            let inode: ino_t
            let birth: Int
            let fraction: Int

            init(_ info: stat) {
                device = info.st_dev
                inode = info.st_ino
                birth = info.st_birthtimespec.tv_sec
                fraction = info.st_birthtimespec.tv_nsec
            }
        }

        struct Stamp: Equatable, Sendable, Codable {
            let identity: Identity
            let bytes: off_t
            let seconds: Int
            let nanos: Int
            let mode: mode_t

            init(_ info: stat) throws {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid()
                else { throw invalid }
                identity = Identity(info)
                bytes = info.st_size
                seconds = info.st_ctimespec.tv_sec
                nanos = info.st_ctimespec.tv_nsec
                mode = info.st_mode & Mode.permissions
            }

            func readable(limit: Int) -> Bool {
                mode == Mode.file && bytes > 0 && bytes <= limit
            }
        }

        static func stamp(_ name: String, in directory: Int32) throws -> Stamp? {
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw invalid }
                return nil
            }
            return try Stamp(info)
        }

        /// Only after a registry change commits. Invalidation follows the
        /// revision even when cleanup is impossible on a damaged file system.
        static func discardInvalidated(_ previous: [Client], retaining current: [Client], in directory: Int32) {
            for old in previous where !current.contains(where: { $0.id == old.id && $0.revision == old.revision }) {
                let filename = name(old.id)
                do {
                    guard let file = try stamp(filename, in: directory) else { continue }
                    guard file.mode == Mode.file, try stamp(filename, in: directory) == file,
                          unlinkat(directory, filename, 0) == 0 else { throw failed }
                    PlanInboxFile.discard(client: old.id, snapshot: file, in: directory)
                } catch {
                    log.error("Could not remove an invalidated plan snapshot")
                }
            }
        }

        static func source(in directory: Int32) -> Stamp? {
            // Only inspect metadata. A missing or unsafe source must not prevent revocation.
            guard let current = try? stamp(Policy.PlanSource.file, in: directory),
                  current.readable(limit: Policy.PlanSource.maxBytes) else { return nil }
            return current
        }

        static func slot(_ client: Client, in directory: Int32) throws -> PlanSlot {
            try PlanSlot(client: client.id, revision: client.revision,
                         file: stamp(name(client.id), in: directory), source: source(in: directory))
        }

        /// The checksum detects accidental damage. File ownership, identity,
        /// registry scope and a fresh source stamp are verified independently.
        struct Record: Codable {
            let identity: Identity
            let source: Stamp
            let snapshot: PlanSnapshot

            func encode() throws -> Data {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let body = try encoder.encode(self)
                guard body.count <= maxBytes - digestSize else { throw full }
                return Data(LibraryFormat.sha(body).utf8) + body
            }

            static func decode(_ data: Data, slot: PlanSlot) throws -> PlanSnapshot {
                guard data.count > digestSize, data.count <= maxBytes else { throw invalid }
                let body = Data(data.dropFirst(digestSize))
                guard data.prefix(digestSize).elementsEqual(LibraryFormat.sha(body).utf8),
                      let record = try? JSONDecoder().decode(Self.self, from: body),
                      record.identity == slot.file?.identity, record.source == slot.source,
                      record.snapshot.grant.clientID == slot.client,
                      record.snapshot.grant.clientRevision == slot.revision else { throw invalid }
                try record.snapshot.content.validate(grant: record.snapshot.grant)
                // Reject unknown, missing or duplicated fields ignored by Decodable.
                guard try record.encode() == data else { throw invalid }
                return record.snapshot
            }
        }

        static func read(_ slot: PlanSlot, in directory: Int32) throws -> Data {
            guard slot.hasSource, let expected = slot.file, expected.readable(limit: maxBytes) else {
                throw invalid
            }
            let fd = openat(directory, name(slot.client), Mode.read)
            guard fd >= 0 else { throw invalid }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, try Stamp(info) == expected,
                  let data = try? handle.read(upToCount: Int(expected.bytes) + 1),
                  data.count == expected.bytes, fstat(fd, &info) == 0, try Stamp(info) == expected else {
                throw invalid
            }
            return data
        }
    }
}

extension MCPAccess.Registry {
    private typealias File = MCPAccess.PlanFile
    private typealias Mode = MCPAccess.Mode

    package func checkPlanHome(_ url: URL) throws {
        guard try MCPAccess.direct(home) == MCPAccess.direct(url) else { throw File.stale }
    }

    package func planSlot(for client: MCPAccess.Client) throws -> MCPAccess.PlanSlot {
        try withPlanDirectory(client: client, writing: false) { directory, check in
            let slot = try File.slot(client, in: directory)
            try check()
            return slot
        }
    }

    // Discovery without a grant has no reason to stat the private plan source.
    func admittedPlan(for client: MCPAccess.Client) throws -> MCPAccess.PlanSlot {
        try withPlanDirectory(client: client, writing: false) { directory, check in
            guard let file = try File.stamp(File.name(client.id), in: directory),
                  file.readable(limit: File.maxBytes), let source = File.source(in: directory) else {
                throw MCPAccess.ClientPolicy.denied
            }
            try check()
            return MCPAccess.PlanSlot(client: client.id, revision: client.revision, file: file, source: source)
        }
    }

    func readPlan(for client: MCPAccess.Client, pin: (MCPAccess.PlanSlot?) throws -> Void = { _ in })
        throws -> (MCPAccess.PlanSnapshot, MCPAccess.PlanSlot)? {
        let pair: (Data, MCPAccess.PlanSlot)? = try withPlanDirectory(client: client, writing: false) { directory, check in
            guard let file = try File.stamp(File.name(client.id), in: directory), file.bytes > 0 else {
                try pin(nil)
                return nil
            }
            let slot = MCPAccess.PlanSlot(client: client.id, revision: client.revision, file: file,
                                          source: File.source(in: directory))
            try pin(slot)
            let bytes = try File.read(slot, in: directory)
            try check()
            return (bytes, slot)
        }
        guard let (bytes, slot) = pair else { return nil }
        // JSON decoding must not block a concurrent revocation.
        let value = try File.Record.decode(bytes, slot: slot)
        guard try planSlot(for: client) == slot else { throw File.stale }
        return (value, slot)
    }

    package func currentPlan(for client: MCPAccess.Client) throws -> MCPAccess.PlanSnapshot? {
        try readPlan(for: client)?.0
    }

    @discardableResult
    package func publishPlan(_ content: MCPAccess.PlanExport, capabilities: [MCPAccess.PlanGrant.Capability],
                             for client: MCPAccess.Client, replacing slot: MCPAccess.PlanSlot,
                             beforeCommit: @Sendable () throws -> Void = {}) throws -> MCPAccess.PlanSnapshot {
        let grant = try MCPAccess.PlanGrant(client: client, projects: content.projects.map(\.id),
                                            capabilities: capabilities)
        try content.validate(grant: grant)
        let snapshot = MCPAccess.PlanSnapshot(grant: grant, content: content)
        try writePlan(snapshot, client: client, replacing: slot, beforeCommit: beforeCommit)
        return snapshot
    }

    package func revokePlan(for client: MCPAccess.Client, replacing slot: MCPAccess.PlanSlot) throws {
        try writePlan(nil, client: client, replacing: slot)
    }

    private func writePlan(_ snapshot: MCPAccess.PlanSnapshot?, client: MCPAccess.Client,
                           replacing slot: MCPAccess.PlanSlot,
                           beforeCommit: @Sendable () throws -> Void = {}) throws {
        let trace = UUID().uuidString
        do {
            try Task.checkCancellation()
            func validate(_ current: MCPAccess.PlanSlot) throws {
                guard current.client == slot.client, current.revision == slot.revision,
                      current.file == slot.file, snapshot == nil || current.source == slot.source
                else { throw File.stale }
            }
            try validate(planSlot(for: client))
            // Encode and sync outside the exclusive registry lock, so other
            // clients can still use their document grants during a large export.
            guard let directory = try self.directory() else { throw File.failed }
            defer { close(directory) }
            let temporary = Mode.staging + UUID().uuidString
            let fd = openat(directory, temporary, Mode.create, Mode.file)
            guard fd >= 0 else { throw File.failed }
            defer { close(fd) }
            let identity = try LibraryFiles.Identity.file(fd)
            var committed = false
            defer {
                if !committed, identity.matches(directory, name: temporary) {
                    _ = unlinkat(directory, temporary, 0)
                }
            }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw File.failed }
            let body: Data
            if let snapshot {
                guard let source = slot.source else { throw File.stale }
                body = try File.Record(identity: File.Identity(info), source: source, snapshot: snapshot).encode()
            } else {
                body = Data()
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: body)
            try handle.synchronize()
            guard fstat(fd, &info) == 0 else { throw File.failed }
            let staged = try File.Stamp(info)
            guard staged.mode == Mode.file, staged.bytes == body.count else { throw File.failed }
            try withPlanDirectory(client: client, writing: true) { locked, check in
                try Task.checkCancellation()
                try validate(File.slot(client, in: locked))
                try check()
                var prepared = false
                defer {
                    if prepared && !committed {
                        MCPAccess.PlanInboxFile.discard(client: client.id, snapshot: staged, in: locked)
                    }
                }
                if let grant = snapshot?.grant, grant.capabilities.contains(.proposals) {
                    let name = MCPAccess.PlanInboxFile.name(client: client.id, snapshot: staged)
                    let inbox = try MCPAccess.PlanInbox(grant: grant)
                    try MCPAccess.PlanInboxFile.publish(inbox, name: name, previous: nil, in: locked) {
                        try validate(File.slot(client, in: locked))
                        try check()
                    }
                    prepared = true
                }
                // Preparing the inbox can block on disk. Recheck the caller's
                // permission and cancellation after that work, before rename.
                try beforeCommit()
                try Task.checkCancellation()
                try validate(File.slot(client, in: locked))
                try check()
                let flags = slot.file == nil ? UInt32(RENAME_EXCL) : 0
                guard try LibraryFiles.Identity.file(directory) == LibraryFiles.Identity.file(locked),
                      try File.stamp(temporary, in: locked) == staged,
                      renameatx_np(locked, temporary, locked, File.name(client.id), flags) == 0 else {
                    throw File.failed
                }
                committed = true
                if let prior = slot.file {
                    MCPAccess.PlanInboxFile.discard(client: client.id, snapshot: prior, in: locked)
                }
            }
            File.log.info("Plan snapshot \(trace, privacy: .public) enabled=\(snapshot != nil)")
        } catch {
            File.log.error("Plan snapshot change failed \(trace, privacy: .public)")
            if error is CancellationError || error is Problem { throw error }
            throw File.failed
        }
    }
}
