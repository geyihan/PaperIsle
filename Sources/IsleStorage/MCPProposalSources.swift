import Foundation
import IsleCore

extension MCPAccess {
    /// Client input contains identities only. Titles and links are always
    /// resolved on this Mac from a revision the client may still read.
    package struct ProposalSource: Hashable, Sendable, Codable {
        package static let limit = 8
        package let library: UUID
        package let document: UUID
        package let revision: UUID

        package init(library: UUID, document: UUID, revision: UUID) {
            self.library = library
            self.document = document
            self.revision = revision
        }

        package static func validate(_ sources: [Self]?) throws {
            guard let sources else { return }
            guard !sources.isEmpty, sources.count <= limit, Set(sources).count == sources.count
            else { throw PlanProposal.invalid }
            var revisions = [UUID: UUID]()
            for source in sources {
                if let previous = revisions.updateValue(source.revision, forKey: source.library),
                   previous != source.revision { throw PlanProposal.invalid }
            }
        }
    }

    package struct ProposalCitation: Codable, Equatable, Sendable {
        package let source: ProposalSource
        package let title: String
        // Local-only proof for a folder-scoped Markdown revision. It is
        // never accepted as a proposal field or returned by a tool.
        package let scopedDigest: String?

        package init(source: ProposalSource, title: String, scopedDigest: String? = nil) {
            self.source = source
            self.title = title
            self.scopedDigest = scopedDigest
        }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.source == rhs.source && lhs.title.utf8.elementsEqual(rhs.title.utf8) &&
            lhs.scopedDigest == rhs.scopedDigest
        }

        /// The authorized folder view filters reference destinations and
        /// can use a different attachment text index. Compare the actual
        /// Markdown and original identities, never those derived projections.
        package static func scopedDigest(for document: Document) throws -> String {
            try Task.checkCancellation()
            var content = document
            content.references = [:]
            content.position = nil
            content.sources = document.sources.map {
                Source(id: $0.id, name: $0.name, digest: $0.digest, segments: [])
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return LibraryFormat.sha(try encoder.encode(content))
        }
    }

    /// Images, paths and text never enter an inbox. Drop each loaded library
    /// before reading the next. Callers recheck revisions at commit or
    /// before showing the preview, without re-entering the registry.
    struct ProposalEvidence {
        let citations: [ProposalCitation]
        private let visited: [(Reader, UUID)]

        init(readers: [Reader], sources: [ProposalSource]?, target: (library: UUID, revision: UUID)? = nil) throws {
            try ProposalSource.validate(sources)
            let requested = sources ?? []
            var revisions = [UUID: UUID]()
            if let target { revisions[target.library] = target.revision }
            for source in requested {
                if let prior = revisions.updateValue(source.revision, forKey: source.library),
                   prior != source.revision { throw LibraryFormat.changed }
            }
            var resolved = [ProposalSource: ProposalCitation]()
            var loaded = [(Reader, UUID)]()
            for (id, revision) in revisions {
                try Task.checkCancellation()
                guard let reader = readers.first(where: { $0.id == id }) else { throw ClientPolicy.denied }
                try autoreleasepool {
                    let book = try reader.load()
                    guard book.revision == revision else { throw LibraryFormat.changed }
                    for source in requested where source.library == id {
                        guard let document = book.documents.first(where: { $0.id == source.document })
                        else { throw ClientPolicy.denied }
                        let digest = target == nil && reader.usesScopedMarkdownRevision
                            ? try ProposalCitation.scopedDigest(for: document) : nil
                        resolved[source] = ProposalCitation(source: source, title: document.title, scopedDigest: digest)
                    }
                }
                loaded.append((reader, revision))
            }
            citations = try requested.map {
                guard let citation = resolved[$0] else { throw ClientPolicy.denied }
                return citation
            }
            visited = loaded
        }

        func verify() throws {
            for (reader, revision) in visited {
                try autoreleasepool { try reader.verifyRevision(revision) }
            }
        }
    }
}

extension MCPAccess.Registry {
    package func planCitations(for client: MCPAccess.Client, proposal: MCPAccess.PlanProposal,
                               at expected: MCPAccess.PlanSlot) throws -> [MCPAccess.ProposalCitation] {
        guard try pendingProposals(for: client, at: expected).contains(proposal) else { throw MCPAccess.ClientPolicy.stale }
        let evidence = try evidence(for: client, sources: proposal.sources)
        guard try planSlot(for: client) == expected else { throw MCPAccess.ClientPolicy.stale }
        try evidence.verify()
        return evidence.citations
    }
}
