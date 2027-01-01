import Foundation
import IsleCore

extension MCPAccess {
    /// A proposal is inert until reviewed. Only structured schedule values
    /// and revision-bound library references may accompany its plain title.
    package struct PlanProposal: Equatable, Sendable, Codable, Identifiable {
        package let id: UUID
        package let revision: UUID
        package let project: UUID
        package let title: String
        package let schedule: PlanSchedule?
        package let sources: [ProposalSource]?

        package static let titleLimit = Policy.PlanSource.maxTitle
        static let invalid = Problem("提案内容或快照范围无效。")
        private static let unsafe = CharacterSet.controlCharacters.union(.newlines)

        package init(id: UUID, revision: UUID, project: UUID, title: String, schedule: PlanSchedule? = nil,
                     sources: [ProposalSource]? = nil) throws {
            self.id = id
            self.revision = revision
            self.project = project
            self.title = title
            self.schedule = schedule
            self.sources = sources
            try validate()
        }

        private enum CodingKeys: String, CodingKey { case id, revision, project, title, schedule, sources }

        package init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            if fields.contains(.sources) {
                let records = try fields.nestedUnkeyedContainer(forKey: .sources)
                guard let count = records.count, count > .zero, count <= ProposalSource.limit else { throw Self.invalid }
            }
            try self.init(id: fields.decode(UUID.self, forKey: .id),
                          revision: fields.decode(UUID.self, forKey: .revision),
                          project: fields.decode(UUID.self, forKey: .project),
                          title: fields.decode(String.self, forKey: .title),
                          schedule: fields.contains(.schedule) ? fields.decode(PlanSchedule.self, forKey: .schedule) : nil,
                          sources: fields.contains(.sources) ? fields.decode([ProposalSource].self, forKey: .sources) : nil)
        }

        func validate() throws {
            try ProposalSource.validate(sources)
            guard !title.isEmpty, title.utf8.count <= Self.titleLimit * 4, title.count <= Self.titleLimit,
                  title == title.clean, title.rangeOfCharacter(from: Self.unsafe) == nil else {
                throw Self.invalid
            }
        }
    }

    /// A single grant generation owns a finite set of request receipts. Once
    /// reviewed, only the digest remains so retries cannot recreate the draft.
    struct PlanInbox: Equatable, Sendable, Codable {
        static let capacity = 64
        static let full = Problem("此快照的提案已达上限。")
        static let conflict = Problem("提案标识已使用或提案已处理。")

        struct Entry: Equatable, Sendable, Codable {
            let id: UUID
            let digest: String
            var proposal: PlanProposal?
        }

        let client: UUID
        let clientRevision: UUID
        let generation: UUID
        private(set) var entries: [Entry] = []

        init(grant: PlanGrant) throws {
            guard grant.capabilities.contains(.proposals) else { throw PlanProposal.invalid }
            client = grant.clientID
            clientRevision = grant.clientRevision
            generation = grant.generation
        }

        private enum CodingKeys: String, CodingKey { case client, clientRevision, generation, entries }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let pending = try fields.nestedUnkeyedContainer(forKey: .entries)
            guard let count = pending.count, count <= Self.capacity else { throw PlanProposal.invalid }
            client = try fields.decode(UUID.self, forKey: .client)
            clientRevision = try fields.decode(UUID.self, forKey: .clientRevision)
            generation = try fields.decode(UUID.self, forKey: .generation)
            entries = try fields.decode([Entry].self, forKey: .entries)
        }

        private static func digest(_ value: PlanProposal) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try LibraryFormat.sha(encoder.encode(value))
        }

        func validate(grant: PlanGrant) throws {
            guard client == grant.clientID, clientRevision == grant.clientRevision,
                  generation == grant.generation, grant.capabilities.contains(.proposals),
                  entries.count <= Self.capacity, Set(entries.map(\.id)).count == entries.count else {
                throw PlanProposal.invalid
            }
            for entry in entries {
                try Task.checkCancellation()
                guard LibraryFormat.validDigest(entry.digest) else { throw PlanProposal.invalid }
                if let proposal = entry.proposal {
                    try proposal.validate()
                    guard proposal.id == entry.id, proposal.revision == generation,
                          grant.projects.contains(proposal.project), try Self.digest(proposal) == entry.digest
                    else { throw PlanProposal.invalid }
                }
            }
        }

        /// The wire response must be identical on insertion and exact replay.
        /// Never disclose whether a person has reviewed the proposal.
        mutating func submit(_ proposal: PlanProposal, grant: PlanGrant) throws -> Bool {
            try validate(grant: grant)
            try proposal.validate()
            guard proposal.revision == generation, grant.projects.contains(proposal.project)
            else { throw PlanProposal.invalid }
            let digest = try Self.digest(proposal)
            if let existing = entries.first(where: { $0.id == proposal.id }) {
                guard existing.digest == digest else { throw Self.conflict }
                return false
            }
            guard entries.count < Self.capacity else { throw Self.full }
            // The Mac's civil time rules apply to a fresh submission. Do
            // not let a timezone change invalidate unrelated inbox records.
            _ = try proposal.schedule?.resolved()
            entries.append(Entry(id: proposal.id, digest: digest, proposal: proposal))
            return true
        }

        /// Only the application may consume the exact proposal it previewed.
        /// No plan edit is implied by this operation.
        mutating func consume(_ expected: PlanProposal, grant: PlanGrant) throws {
            try validate(grant: grant)
            try expected.validate()
            guard let index = entries.firstIndex(where: { $0.id == expected.id }),
                  entries[index].proposal == expected,
                  try Self.digest(expected) == entries[index].digest else { throw Self.conflict }
            entries[index].proposal = nil
        }
    }
}
