import Darwin
import Foundation
import IsleCore
import OSLog

extension MCPAccess {
    enum NoteFile {
        static func name(client: UUID, library: UUID) -> String {
            "mcp-notes-\(client.uuidString)-\(library.uuidString).bin"
        }

        static func read(_ client: Client, library: UUID, in directory: Int32) throws -> (NoteInbox, PlanFile.Stamp) {
            let file = name(client: client.id, library: library)
            let (box, stamp) = try PlanInboxFile.readRecord(NoteInbox.self, name: file, in: directory)
            try box.validate(for: client, library: library)
            return (box, stamp)
        }

        static func discardInvalidated(_ previous: [Client], retaining current: [Client], in directory: Int32) {
            for old in previous where !current.contains(where: { $0.id == old.id && $0.revision == old.revision }) {
                for grant in old.grants {
                    let file = name(client: old.id, library: grant.id)
                    do {
                        guard let stamp = try PlanFile.stamp(file, in: directory) else { continue }
                        guard stamp.mode == Mode.file, try PlanFile.stamp(file, in: directory) == stamp,
                              unlinkat(directory, file, 0) == 0 else { throw Mode.failed }
                    } catch {
                        Mode.log.error("Could not remove invalidated note inbox")
                    }
                }
            }
        }
    }
}

extension MCPAccess.Registry {
    private typealias Notes = MCPAccess.NoteFile
    private typealias Box = MCPAccess.NoteInbox
    private typealias Access = MCPAccess
    private typealias Envelope = MCPAccess.PlanInboxFile

    package func noteState(for client: MCPAccess.Client, library: UUID) throws -> MCPAccess.NoteState {
        guard client.grants.contains(where: { $0.id == library }) else { throw Box.stale }
        return try withPlanDirectory(client: client, writing: false) { directory, check in
            let name = Notes.name(client: client.id, library: library)
            let stamp = try Access.PlanFile.stamp(name, in: directory)
            let box = stamp == nil ? nil : try? Notes.read(client, library: library, in: directory).0
            try Task.checkCancellation()
            try check()
            guard try Access.PlanFile.stamp(name, in: directory) == stamp else { throw Box.stale }
            return Access.NoteState(client: client.id, revision: client.revision, library: library, stamp: stamp,
                                    generation: box?.generation, proposals: box?.entries.compactMap(\.proposal) ?? [],
                                    received: box?.entries.count ?? .zero,
                                    damaged: stamp != nil && box == nil)
        }
    }

    package func configureNotes(for client: MCPAccess.Client, library: UUID,
                                replacing state: MCPAccess.NoteState, enabled: Bool) throws {
        guard let grant = client.grants.first(where: { $0.id == library }),
              state.client == client.id, state.revision == client.revision, state.library == library,
              enabled != (state.generation != nil || state.damaged) else { throw Box.stale }
        // Revocation must work when a drive is offline. A disabled record
        // contains no content and invalidates all earlier setup previews.
        let revision = enabled ? try grant.load().revision : nil
        let box = Box(client: client.id, revision: client.revision, library: library, generation: enabled ? UUID() : nil)
        let name = Notes.name(client: client.id, library: library)
        try withPlanDirectory(client: client, writing: true) { directory, check in
            guard try Access.PlanFile.stamp(name, in: directory) == state.stamp else { throw Box.stale }
            try Envelope.publish(box, name: name, previous: state.stamp, in: directory) {
                try check()
                if let revision { try grant.verifyRevision(revision) }
                try check()
            }
        }
        Access.Mode.log.info("MCP note permission changed, enabled=\(enabled, privacy: .public)")
    }

    func noteSlots(for client: MCPAccess.Client) throws -> [UUID: MCPAccess.PlanFile.Stamp] {
        try withPlanDirectory(client: client, writing: false) { directory, check in
            var slots = [UUID: MCPAccess.PlanFile.Stamp]()
            for grant in client.grants {
                let name = Notes.name(client: client.id, library: grant.id)
                slots[grant.id] = try? MCPAccess.PlanFile.stamp(name, in: directory)
            }
            try check()
            return slots
        }
    }

    func noteTargets(for client: MCPAccess.Client, matching slots: [UUID: MCPAccess.PlanFile.Stamp]) throws -> [UUID: UUID] {
        try withPlanDirectory(client: client, writing: false) { directory, check in
            var targets = [UUID: UUID]()
            for library in client.grants.map(\.id) {
                try Task.checkCancellation()
                let name = Notes.name(client: client.id, library: library)
                guard let expected = slots[library],
                      (try? Access.PlanFile.stamp(name, in: directory)) == expected else { continue }
                if let (box, stamp) = try? Notes.read(client, library: library, in: directory), stamp == expected {
                    targets[library] = box.generation
                }
            }
            try Task.checkCancellation()
            try check()
            return targets
        }
    }

    func checkNotes(for client: MCPAccess.Client, expected: [UUID: UUID]) throws {
        try withPlanDirectory(client: client, writing: false) { directory, check in
            for (library, generation) in expected {
                guard client.grants.contains(where: { $0.id == library }),
                      try Notes.read(client, library: library, in: directory).0.generation == generation
                else { throw Box.stale }
            }
            try check()
        }
    }

    private func updateNotes(_ proposal: MCPAccess.NoteProposal, client: MCPAccess.Client,
                             change: (inout Box) throws -> Void, commit: (Int32) throws -> Void) throws {
        guard client.grants.contains(where: { $0.id == proposal.library }) else { throw Box.stale }
        let name = Notes.name(client: client.id, library: proposal.library)
        try withPlanDirectory(client: client, writing: true) { directory, check in
            let (original, stamp) = try Notes.read(client, library: proposal.library, in: directory)
            guard original.generation == proposal.grant else { throw Box.stale }
            var next = original
            try change(&next)
            try Task.checkCancellation()
            func verify() throws {
                try check()
                guard try Access.PlanFile.stamp(name, in: directory) == stamp else { throw Box.stale }
            }
            if next == original {
                try verify()
                try commit(directory)
                try verify()
            } else {
                try next.validate(for: client, library: proposal.library)
                try Envelope.publish(next, name: name, previous: stamp, in: directory) {
                    try verify()
                    try commit(directory)
                    try verify()
                }
            }
        }
    }

    func enqueueNote(_ proposal: MCPAccess.NoteProposal, client: MCPAccess.Client, audit: () throws -> Void) throws {
        try updateNotes(proposal, client: client, change: { try $0.submit(proposal) }) { _ in
            try audit()
            try Task.checkCancellation()
        }
    }

    private func noteEvidence(_ proposal: MCPAccess.NoteProposal, client: MCPAccess.Client) throws -> MCPAccess.ProposalEvidence {
        guard try noteState(for: client, library: proposal.library).proposals.contains(proposal) else { throw Box.stale }
        return try evidence(for: client, sources: proposal.sources, target: (proposal.library, proposal.revision))
    }

    package func noteCitations(for client: MCPAccess.Client, proposal: MCPAccess.NoteProposal) throws -> [MCPAccess.ProposalCitation] {
        let value = try noteEvidence(proposal, client: client)
        guard try noteState(for: client, library: proposal.library).proposals.contains(proposal) else { throw Box.stale }
        try value.verify()
        return value.citations
    }

    /// Rejection does not reopen any source material. Approval verifies the
    /// exact titles and revisions the reviewer saw, including the target.
    package func consumeNote(_ expected: MCPAccess.NoteProposal, for client: MCPAccess.Client,
                             approving citations: [MCPAccess.ProposalCitation]?,
                             beforeCommit: (Int32) throws -> Void) throws {
        let evidence = try citations.map { reviewed in
            let value = try noteEvidence(expected, client: client)
            guard reviewed == value.citations else { throw Box.stale }
            return value
        }
        try updateNotes(expected, client: client, change: { try $0.consume(expected) }) { directory in
            guard let evidence else { return }
            try evidence.verify()
            try beforeCommit(directory)
        }
        Access.Mode.log.info("MCP note reviewed, approved=\(citations != nil, privacy: .public)")
    }
}
