import Foundation
import IsleCore
import IsleStorage
import OSLog

/// Approved proposals are local user drafts. They outlive the client and
/// never appear in the snapshot or a subsequent MCP response.
enum MCPProposalDrafts {
    enum Rule: LocalArchivePolicy {
        static let file = "local-proposal-drafts.json"
        static let maxBytes = Policy.mebibyte
        static let capacity = 256
        static let schema = 1
        static let field = "草稿标题"
        static let project = "提案项目"
        static let source = "来源标题"
        static let stale = Problem("提案或草稿已变更，请重新加载。")
        static let unavailable = Problem("本机提案草稿无法安全读写，原文件已保留。")
        static let full = Problem("本机提案草稿已满，请先整理已保存的草稿。")
        static let log = Logger(subsystem: Policy.subsystem, category: "proposal-drafts")
    }

    struct Draft: Identifiable, Equatable, Sendable, Codable {
        let id: UUID
        fileprivate let receipt: String
        var title: String
        // Optional fields are omitted on encoding. An existing title-only
        // archive must still round-trip exactly, including interrupted approvals.
        let projectTitle: String?
        let schedule: MCPAccess.PlanSchedule?
        let citations: [MCPAccess.ProposalCitation]?

        func matches(_ other: Self) -> Bool {
            self == other && title.utf8.elementsEqual(other.title.utf8) &&
            (projectTitle ?? "").utf8.elementsEqual((other.projectTitle ?? "").utf8)
        }
    }

    private struct Archive: Codable {
        let schema: Int
        var drafts: [Draft]
    }

    private typealias File = LocalArchiveFile<Rule>

    static func validate(_ title: String) throws {
        try PlanPolicy.check(title, Rule.field, limit: PlanPolicy.maxTitle)
    }

    private static func encode(_ archive: Archive) throws -> Data {
        guard archive.schema == Rule.schema, archive.drafts.count <= Rule.capacity,
              Set(archive.drafts.map(\.id)).count == archive.drafts.count,
              Set(archive.drafts.map(\.receipt)).count == archive.drafts.count else { throw Rule.unavailable }
        for draft in archive.drafts {
            guard LibraryFormat.validDigest(draft.receipt) else { throw Rule.unavailable }
            try validate(draft.title)
            if let project = draft.projectTitle { try PlanPolicy.check(project, Rule.project, limit: PlanPolicy.maxTitle) }
            if let citations = draft.citations {
                try MCPAccess.ProposalSource.validate(citations.map(\.source))
                guard citations.count <= MaterialPolicy.perTask else { throw Rule.unavailable }
                for citation in citations {
                    if let digest = citation.scopedDigest, !LibraryFormat.validDigest(digest) { throw Rule.unavailable }
                    try PlanPolicy.check(citation.title, Rule.source, limit: Policy.maxName)
                }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(archive)
        guard bytes.count <= Rule.maxBytes else { throw Rule.full }
        return bytes
    }

    private static func decode(_ bytes: Data?) throws -> Archive {
        guard let bytes else { return Archive(schema: Rule.schema, drafts: []) }
        guard let archive = try? JSONDecoder().decode(Archive.self, from: bytes),
              try encode(archive) == bytes else { throw Rule.unavailable }
        return archive
    }

    static func load(home: URL) throws -> [Draft] {
        try decode(File(home: home).read()).drafts
    }

    /// Called by consumeProposal with the directory already locked. A crash
    /// between draft publication and receipt publication is safe to retry.
    static func insertLocked(_ proposal: MCPAccess.PlanProposal, client: UUID,
                             title: String, home: URL, lockedDirectory: Int32,
                             projectTitle: String? = nil, citations: [MCPAccess.ProposalCitation] = []) throws {
        try validate(title)
        guard citations.map(\.source) == (proposal.sources ?? []) else { throw Rule.stale }
        let key = [client, proposal.revision, proposal.id].map(\.uuidString).joined()
        let receipt = LibraryFormat.sha(Data(key.utf8))
        let file = try File(home: home, matchingLockedDirectory: lockedDirectory)
        let bytes = try file.read()
        var archive = try decode(bytes)
        if let existing = archive.drafts.first(where: { $0.receipt == receipt }) {
            // A previous app may have persisted only the title before
            // publishing the receipt. Never add fields to a reviewed draft.
            guard existing.title.utf8.elementsEqual(title.utf8), existing.schedule == proposal.schedule,
                  existing.projectTitle == nil || existing.projectTitle?.utf8.elementsEqual((projectTitle ?? "").utf8) == true,
                  (existing.citations ?? []) == citations else { throw Rule.stale }
            return
        }
        guard archive.drafts.count < Rule.capacity else { throw Rule.full }
        let draft = Draft(id: UUID(), receipt: receipt, title: title, projectTitle: projectTitle,
                          schedule: proposal.schedule, citations: citations.isEmpty ? nil : citations)
        archive.drafts.insert(draft, at: .zero)
        try file.replaceLocked(encode(archive), replacing: bytes)
        Rule.log.info("Local proposal draft saved")
    }

    static func change(_ expected: Draft, title: String?, home: URL) throws {
        let file = try File(home: home)
        let bytes = try file.read()
        var archive = try decode(bytes)
        guard let index = archive.drafts.firstIndex(where: { $0.matches(expected) }) else { throw Rule.stale }
        if let title {
            try validate(title)
            archive.drafts[index].title = title
        } else {
            archive.drafts.remove(at: index)
        }
        try Task.checkCancellation()
        try file.publish(encode(archive), replacing: bytes)
        Rule.log.info("Local proposal draft updated, removed=\(title == nil)")
    }

    /// Decode off the main actor. The planner only compares bytes while
    /// holding the shared home directory lock immediately before publication.
    static func revisionCheck(_ expected: Draft, home: URL) throws -> @Sendable () throws -> Void {
        let bytes = try File(home: home).read()
        guard try decode(bytes).drafts.contains(where: { $0.matches(expected) }) else { throw Rule.stale }
        return {
            guard try File(home: home).read() == bytes else { throw Rule.stale }
        }
    }

    /// A crash between publishing the plan and removing the draft leaves a
    /// recoverable pair. Only consume the original draft for this plan revision.
    static func finish(_ expected: Draft, home: URL, verifyPlan: @escaping @Sendable () throws -> Void) throws {
        let file = try File(home: home)
        try file.exclusively {
            let bytes = try file.read()
            var archive = try decode(bytes)
            guard let index = archive.drafts.firstIndex(where: { $0.matches(expected) }) else { throw Rule.stale }
            archive.drafts.remove(at: index)
            try file.replaceLocked(encode(archive), replacing: bytes, validateBeforeRename: verifyPlan)
        }
    }
}
