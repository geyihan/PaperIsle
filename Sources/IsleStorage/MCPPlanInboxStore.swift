import Darwin
import Foundation
import IsleCore
import OSLog

extension MCPAccess {
    /// Separate from the read-only snapshot. Writing a receipt must not
    /// invalidate unrelated page cursors or change a grant's generation.
    enum PlanInboxFile {
        typealias Stamp = PlanFile.Stamp
        static let maxBytes = MCPAccess.maxBytes
        static let unavailable = Problem("无法安全读写提案收件记录，请核对计划授权。")
        private static let digestSize = LibraryFormat.sha(Data()).utf8.count

        // Derive the slot from a pinned file identity, never a supplied path.
        // This also permits cleanup when the old snapshot is no longer decodable.
        static func name(client: UUID, snapshot: Stamp) -> String {
            let id = snapshot.identity
            return "mcp-inbox-\(client.uuidString)-\(id.device)-\(id.inode)-\(id.birth)-\(id.fraction).bin"
        }

        private struct Record<Payload: Codable>: Codable {
            let identity: PlanFile.Identity
            let inbox: Payload

            func encode() throws -> Data {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let body = try encoder.encode(self)
                guard body.count <= maxBytes - digestSize else { throw unavailable }
                return Data(LibraryFormat.sha(body).utf8) + body
            }
        }

        static func read(_ name: String, grant: PlanGrant, in directory: Int32) throws -> (PlanInbox, Stamp) {
            let (inbox, stamp) = try readRecord(PlanInbox.self, name: name, in: directory)
            try inbox.validate(grant: grant)
            return (inbox, stamp)
        }

        static func readRecord<Payload: Codable>(_ type: Payload.Type, name: String,
                                                 in directory: Int32) throws -> (Payload, Stamp) {
            guard let prior = try PlanFile.stamp(name, in: directory),
                  prior.readable(limit: maxBytes), prior.bytes > digestSize else { throw unavailable }
            let fd = openat(directory, name, Mode.read)
            guard fd >= 0 else { throw unavailable }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, try Stamp(info) == prior,
                  let bytes = try? handle.read(upToCount: Int(prior.bytes) + 1), bytes.count == prior.bytes,
                  fstat(fd, &info) == 0, try Stamp(info) == prior else { throw unavailable }
            let body = Data(bytes.dropFirst(digestSize))
            guard bytes.prefix(digestSize).elementsEqual(LibraryFormat.sha(body).utf8),
                  let record = try? JSONDecoder().decode(Record<Payload>.self, from: body),
                  record.identity == prior.identity, try record.encode() == bytes,
                  try PlanFile.stamp(name, in: directory) == prior else { throw unavailable }
            return (record.inbox, prior)
        }

        /// Held under the same exclusive directory lock as revocation.
        /// Never bootstrap a missing inbox when handling a tool call.
        static func publish<Payload: Codable>(_ inbox: Payload, name: String, previous: Stamp?, in directory: Int32,
                            beforeCommit: () throws -> Void) throws {
            try Task.checkCancellation()
            let temporary = Mode.staging + UUID().uuidString
            let fd = openat(directory, temporary, Mode.create, Mode.file)
            guard fd >= 0 else { throw unavailable }
            defer { close(fd) }
            let identity = try LibraryFiles.Identity.file(fd)
            var committed = false
            defer {
                if !committed, identity.matches(directory, name: temporary) {
                    _ = unlinkat(directory, temporary, 0)
                }
            }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw unavailable }
            let body = try Record(identity: PlanFile.Identity(info), inbox: inbox).encode()
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            do {
                try handle.write(contentsOf: body)
                try handle.synchronize()
            } catch { throw unavailable }
            guard fstat(fd, &info) == 0 else { throw unavailable }
            let staged = try Stamp(info)
            guard staged.readable(limit: maxBytes), staged.bytes == body.count,
                  try PlanFile.stamp(name, in: directory) == previous else { throw unavailable }
            try Task.checkCancellation()
            try beforeCommit()
            let flags = previous == nil ? UInt32(RENAME_EXCL) : 0
            guard try PlanFile.stamp(temporary, in: directory) == staged,
                  try PlanFile.stamp(name, in: directory) == previous,
                  renameatx_np(directory, temporary, directory, name, flags) == 0 else { throw unavailable }
            committed = true
        }

        static func discard(client: UUID, snapshot: Stamp, in directory: Int32) {
            let file = name(client: client, snapshot: snapshot)
            do {
                guard let stamp = try PlanFile.stamp(file, in: directory) else { return }
                guard stamp.mode == Mode.file, try PlanFile.stamp(file, in: directory) == stamp,
                      unlinkat(directory, file, 0) == 0 else { throw unavailable }
            } catch { PlanFile.log.error("Could not remove an invalidated proposal inbox") }
        }
    }
}

extension MCPAccess.Registry {
    private typealias InboxFile = MCPAccess.PlanInboxFile

    // Keep snapshot decoding outside the lock. Every operation then checks
    // the same client, slot and source again under the directory lock.
    private func withInbox<T>(client: MCPAccess.Client, slot: MCPAccess.PlanSlot, grant: MCPAccess.PlanGrant,
                              writing: Bool, beforeCommit: (Int32) throws -> Void = { _ in },
                              change: (inout MCPAccess.PlanInbox) throws -> T) throws -> T {
        guard let source = slot.file, grant.capabilities.contains(.proposals) else { throw InboxFile.unavailable }
        let name = InboxFile.name(client: client.id, snapshot: source)
        return try withPlanDirectory(client: client, writing: writing) { directory, check in
            func verify() throws {
                try check()
                guard try MCPAccess.PlanFile.slot(client, in: directory) == slot else { throw InboxFile.unavailable }
            }
            try verify()
            let (original, stamp) = try InboxFile.read(name, grant: grant, in: directory)
            var next = original
            let result = try change(&next)
            try Task.checkCancellation()
            try verify()
            guard try MCPAccess.PlanFile.stamp(name, in: directory) == stamp else { throw InboxFile.unavailable }
            if next != original {
                guard writing else { throw InboxFile.unavailable }
                try next.validate(grant: grant)
                try InboxFile.publish(next, name: name, previous: stamp, in: directory) {
                    try verify()
                    try beforeCommit(directory)
                    try verify()
                }
            } else if writing {
                // Exact replays still need an audit decision.
                try beforeCommit(directory)
                try verify()
            }
            return result
        }
    }

    func enqueue(_ proposal: MCPAccess.PlanProposal, client: MCPAccess.Client,
                 slot: MCPAccess.PlanSlot, grant: MCPAccess.PlanGrant, audit: () throws -> Void) throws {
        try grant.require(.proposals, client: client, generation: proposal.revision, project: proposal.project)
        try withInbox(client: client, slot: slot, grant: grant, writing: true, beforeCommit: { _ in
            try audit()
            // The audit may have waited on another process. Only submission
            // can still abort here: approval may already have saved a draft.
            try Task.checkCancellation()
        }) {
            _ = try $0.submit(proposal, grant: grant)
        }
    }

    package func pendingProposals(for client: MCPAccess.Client, at expected: MCPAccess.PlanSlot) throws
        -> [MCPAccess.PlanProposal] {
        guard let (snapshot, slot) = try readPlan(for: client), slot == expected else { throw InboxFile.unavailable }
        return try withInbox(client: client, slot: slot, grant: snapshot.grant, writing: false) {
            $0.entries.compactMap(\.proposal)
        }
    }

    /// The application may durably save a local draft before consuming the
    /// receipt. The callback borrows the locked directory for identity checks
    /// only. It must not close the descriptor or acquire a second lock.
    package func consumeProposal(_ proposal: MCPAccess.PlanProposal, for client: MCPAccess.Client,
                                 at expected: MCPAccess.PlanSlot, approving citations: [MCPAccess.ProposalCitation]? = nil,
                                 beforeCommit: (Int32) throws -> Void) throws {
        guard let (snapshot, slot) = try readPlan(for: client), slot == expected else { throw InboxFile.unavailable }
        let grant = snapshot.grant
        try grant.require(.proposals, client: client, generation: proposal.revision, project: proposal.project)
        let evidence = try citations.map { reviewed in
            let current = try self.evidence(for: client, sources: proposal.sources)
            guard current.citations == reviewed else { throw MCPAccess.ClientPolicy.stale }
            return current
        }
        try withInbox(client: client, slot: slot, grant: grant, writing: true, beforeCommit: { directory in
            try evidence?.verify()
            try beforeCommit(directory)
        }) {
            try $0.consume(proposal, grant: grant)
        }
    }
}
