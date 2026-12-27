import Foundation
import IsleCore
import IsleStorage
import OSLog

/// Approved titles are local user drafts. They outlive the client and
/// never appear in the snapshot or a subsequent MCP response.
enum MCPProposalDrafts {
    enum Rule: LocalArchivePolicy {
        static let file = "local-proposal-drafts.json"
        static let maxBytes = Policy.mebibyte
        static let capacity = 256
        static let schema = 1
        static let field = "草稿标题"
        static let stale = Problem("提案或草稿已变更，请重新加载。")
        static let unavailable = Problem("本机提案草稿无法安全读写，原文件已保留。")
        static let full = Problem("本机提案草稿已满，请先整理已保存的草稿。")
        static let log = Logger(subsystem: Policy.subsystem, category: "proposal-drafts")
    }

    struct Draft: Identifiable, Equatable, Sendable, Codable {
        let id: UUID
        fileprivate let receipt: String
        var title: String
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
                             title: String, home: URL, lockedDirectory: Int32) throws {
        try validate(title)
        let key = [client, proposal.revision, proposal.id].map(\.uuidString).joined()
        let receipt = LibraryFormat.sha(Data(key.utf8))
        let file = try File(home: home, matchingLockedDirectory: lockedDirectory)
        let bytes = try file.read()
        var archive = try decode(bytes)
        if let existing = archive.drafts.first(where: { $0.receipt == receipt }) {
            guard existing.title == title else { throw Rule.stale }
            return
        }
        guard archive.drafts.count < Rule.capacity else { throw Rule.full }
        archive.drafts.insert(Draft(id: UUID(), receipt: receipt, title: title), at: .zero)
        try file.replaceLocked(encode(archive), replacing: bytes)
        Rule.log.info("Local proposal draft saved")
    }

    static func change(_ expected: Draft, title: String?, home: URL) throws {
        let file = try File(home: home)
        let bytes = try file.read()
        var archive = try decode(bytes)
        guard let index = archive.drafts.firstIndex(of: expected) else { throw Rule.stale }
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
}
