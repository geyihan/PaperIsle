import CryptoKit
import Foundation
import IsleCore
import IsleStorage
import OSLog

/// A proposal can only become an unassigned draft. Selecting a writable
/// library and saving a new note are separate, explicit editor operations.
struct MCPNoteDraft: Sendable {
    typealias Consume = @Sendable (_ beforeCommit: (Int32) throws -> Void) throws -> Void
    private enum Rule {
        static let name = "MCP 笔记 · "
        static let namespace = "paperisle.mcp.note.draft"
        static let references = "## 关联资料"
    }

    static let receiptPending = Problem("笔记已存入本机草稿箱，提案回执未确认。请刷新提案后核对，重试时保持内容一致。")
    static let missingImage = Problem("提案不含图片原件。请先删除正文中的纸屿图片链接，另存为新笔记时再粘贴图片。")

    let proposal: MCPAccess.NoteProposal
    let title: String
    let body: String
    let citations: [MCPAccess.ProposalCitation]
    let client: MCPAccess.Client

    static func isApproved(_ record: DraftRecord) -> Bool {
        !record.existing && record.folderID == nil && record.id == record.documentID &&
            record.id == record.libraryID && record.libraryName.hasPrefix(Rule.name)
    }

    // The client controls request_id. Use a local namespace and include
    // the client and grant generation so distinct reviewers cannot collide.
    private var recordID: UUID {
        let keys = [client.id, proposal.grant, proposal.library, proposal.id]
        let input = Rule.namespace + keys.map(\.uuidString).joined()
        let digest = SHA256.hash(data: Data(input.utf8))
        return UUID(uuid: digest.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
    }

    func record(in store: DraftStore, home: URL) throws -> DraftRecord {
        try MCPAccess.NoteProposal.validate(title: title, body: body)
        try MCPAccess.ProposalSource.validate(proposal.sources)
        guard citations.count <= MCPAccess.ProposalSource.limit,
              citations.map(\.source) == (proposal.sources ?? []) else { throw DraftPolicy.changed }
        var text = body
        if !citations.isEmpty {
            let separator = ClippingMarkdown.Format.paragraph
            text += separator + Rule.references
            for citation in citations {
                try Task.checkCancellation()
                let key = EntryKey(library: citation.source.library, document: citation.source.document)
                guard let url = URL(string: key.link) else { throw DraftPolicy.changed }
                let reference = WorkDayReport.DocumentReference(title: citation.title, url: url)
                text += separator + (try WorkDayReport.documentLink(reference, key: key))
            }
        }
        try MarkdownPolicy.validate(text)
        // An unassigned draft owns no originals. Reject borrowed image
        // paths while the reviewer can still edit the submitted Markdown.
        guard NoteImage.referenced(in: text).isEmpty else { throw Self.missingImage }
        let id = recordID
        let updated = store.items.first { $0.id == id }?.updated ?? .now
        return try QuickCaptureStore.detachedDraft(id: id, name: Rule.name + client.name,
                                                   title: title, body: text, home: home, updated: updated)
    }

    /// Once the draft is on disk it must also be adopted by the editor
    /// queue, even if the final rename of the independent receipt fails.
    func save(in store: DraftStore, home: URL, consume: Consume) throws -> (drafts: DraftStore, confirmed: Bool) {
        try Task.checkCancellation()
        let record = try record(in: store, home: home)
        let insert = try store.prepareApprovedNote(record, in: home)
        var saved: DraftStore?
        let trace = UUID().uuidString
        DraftPolicy.log.info("MCP note approval started \(trace, privacy: .public)")
        do {
            try consume { directory in saved = try insert(directory) }
            guard let saved else { throw DraftPolicy.unavailable }
            DraftPolicy.log.info("MCP note approval recorded \(trace, privacy: .public)")
            return (saved, true)
        } catch {
            DraftPolicy.log.error("MCP note approval interrupted \(trace, privacy: .public), saved=\(saved != nil)")
            guard let saved else { throw error }
            return (saved, false)
        }
    }
}

extension Workspace {
    @MainActor
    func approveNote(_ proposal: MCPAccess.NoteProposal, title: String, body: String,
                     citations: [MCPAccess.ProposalCitation], client: MCPAccess.Client,
                     registry: MCPAccess.Registry) async throws {
        guard !inProgress else { throw DraftPolicy.unavailable }
        let home = files.home
        try registry.checkPlanHome(home)
        let draft = MCPNoteDraft(proposal: proposal, title: title, body: body, citations: citations, client: client)
        try await editors.saveApprovedNote(draft, home: home) { beforeCommit in
            try registry.consumeNote(proposal, for: client, approving: citations, beforeCommit: beforeCommit)
        }
    }
}
