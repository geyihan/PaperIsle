import Foundation
import IsleCore

extension MCPAccess {
    package struct NoteProposal: Codable, Equatable, Identifiable, Sendable {
        package static let titleLimit = Policy.maxName, bodyLimit = Policy.maxNote
        package static let bodyBytes = Policy.maxReply
        private static let titleBytes = titleLimit * 4
        private static let prohibited = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\n\r\t"))
        private static let invalid = Problem("笔记标题或正文为空、过长或含无效字符。")

        package let id: UUID
        package let grant: UUID
        package let library: UUID
        package let revision: UUID
        package let title: String
        package let body: String
        package let sources: [ProposalSource]?

        package init(id: UUID, grant: UUID, library: UUID, revision: UUID, title: String,
                     body: String, sources: [ProposalSource]? = nil) throws {
            self.id = id
            self.grant = grant
            self.library = library
            self.revision = revision
            self.title = title
            self.body = body
            self.sources = sources
            try validate()
        }

        package static func validate(title: String, body: String) throws {
            guard !title.isEmpty, title.utf8.count <= titleBytes, title.count <= titleLimit,
                  title == title.clean, title.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  body.utf8.count <= bodyBytes, body.count <= bodyLimit, !body.clean.isEmpty,
                  body.rangeOfCharacter(from: prohibited) == nil else { throw invalid }
        }

        func validate() throws {
            try Self.validate(title: title, body: body)
            try ProposalSource.validate(sources)
        }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.grant == rhs.grant && lhs.library == rhs.library &&
            lhs.revision == rhs.revision && lhs.sources == rhs.sources &&
            lhs.title.utf8.elementsEqual(rhs.title.utf8) && lhs.body.utf8.elementsEqual(rhs.body.utf8)
        }
    }

    /// The generation is a revocable permission for a single client and
    /// library. Only an explicit decision in the app may issue a generation.
    struct NoteInbox: Codable, Equatable {
        struct Entry: Codable, Equatable {
            let id: UUID
            let digest: String
            var proposal: NoteProposal?
        }

        let client: UUID
        let revision: UUID
        let library: UUID
        let generation: UUID?
        var entries = [Entry]()
        static let capacity = PlanInbox.capacity
        static let stale = Problem("笔记提案、授权或原始资料已变更，请重新载入。")
        static let full = Problem("本库当前授权的笔记提案已满，请在纸屿中核对。")

        private static func digest(_ proposal: NoteProposal) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try LibraryFormat.sha(encoder.encode(proposal))
        }

        func validate(for owner: Client, library expected: UUID) throws {
            guard owner.id == client, owner.revision == revision, library == expected,
                  generation != nil || entries.isEmpty,
                  entries.count <= Self.capacity, Set(entries.map(\.id)).count == entries.count
            else { throw Self.stale }
            for entry in entries {
                try Task.checkCancellation()
                guard LibraryFormat.validDigest(entry.digest) else { throw Self.stale }
                if let value = entry.proposal {
                    try value.validate()
                    guard value.grant == generation, value.library == library, value.id == entry.id,
                          try Self.digest(value) == entry.digest else { throw Self.stale }
                }
            }
        }

        mutating func submit(_ proposal: NoteProposal) throws {
            guard proposal.library == library, proposal.grant == generation else { throw Self.stale }
            try proposal.validate()
            let digest = try Self.digest(proposal)
            if let existing = entries.first(where: { $0.id == proposal.id }) {
                guard existing.digest == digest else { throw Self.stale }
                return
            }
            guard entries.count < Self.capacity else { throw Self.full }
            entries.append(Entry(id: proposal.id, digest: digest, proposal: proposal))
        }

        mutating func consume(_ proposal: NoteProposal) throws {
            guard let index = entries.firstIndex(where: { $0.proposal == proposal }),
                  try Self.digest(proposal) == entries[index].digest else { throw Self.stale }
            entries[index].proposal = nil
        }
    }

    package struct NoteState: Sendable, Equatable {
        package static let capacity = NoteInbox.capacity
        let client: UUID
        let revision: UUID
        let library: UUID
        let stamp: PlanFile.Stamp?
        package let generation: UUID?
        package let proposals: [NoteProposal]
        package let received: Int
        package let damaged: Bool
    }
}
