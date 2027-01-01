import Foundation
import IsleCore
import Testing
@testable import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("MCP 笔记人工核准与本机草稿")
struct MCPNoteDraftTests {
    private enum Sample {
        static let client = "合成整理助手"
        static let otherClient = "第二个合成助手"
        static let folder = "licensed-source"
        static let library = "授权阅读库"
        static let source = "整理要点 [草稿]"
        static let original = "原文保留"
        static let title = "提案"
        static let body = "待审核内容"
        static let edited = "核准后的标题"
        static let text = "café"
        static let equivalent = "cafe\u{301}"
        static let letter = "x"
        static let other = "另一份本机草稿"
        static let imagePath = NoteImage.prefix + LibraryFormat.sha(Data(original.utf8)) + "." + NoteImage.png
        static let image = "![\(NoteImage.label)](\(imagePath))"
        static let fencedImage = "```\n\(image)\n```"
    }

    private struct Pending: Sendable {
        let registry: MCPAccess.Registry
        let client: MCPAccess.Client
        let book: Library
        let proposal: MCPAccess.NoteProposal
        let citations: [MCPAccess.ProposalCitation]

        func state() throws -> MCPAccess.NoteState {
            try registry.noteState(for: client, library: book.id)
        }

        @MainActor
        func approve(in model: Workspace, body: String = Sample.text,
                     references: [MCPAccess.ProposalCitation]? = nil) async throws {
            try await model.approveNote(proposal, title: Sample.edited, body: body,
                                        citations: references ?? citations, client: client, registry: registry)
        }
    }

    private func pending(in model: Workspace, body: String = Sample.body) throws -> Pending {
        let root = model.files.home.appending(path: Sample.folder)
        let empty = try LibraryStore.create(at: root, name: Sample.library)
        let source = Document(title: Sample.source, body: Sample.original)
        let book = try LibraryStore.save(source, in: empty)
        let registry = MCPAccess.Registry(home: model.files.home)
        let issuance = try registry.issue(name: Sample.client)
        let key = try #require(MCPAccess.Key(issuance.token))
        try registry.allow(book, for: issuance.client)
        let client = try #require(try registry.catalog().clients.first { $0.id == issuance.client.id })
        let state = try registry.noteState(for: client, library: book.id)
        try registry.configureNotes(for: client, library: book.id, replacing: state, enabled: true)
        let grant = try #require(try registry.noteState(for: client, library: book.id).generation)
        let reference = MCPAccess.ProposalSource(library: book.id, document: source.id, revision: book.revision)
        let proposal = try MCPAccess.NoteProposal(id: UUID(), grant: grant, library: book.id,
                                                  revision: book.revision, title: Sample.title,
                                                  body: body, sources: [reference])
        try registry.authorize(key).submitNote(proposal)
        let citations = try registry.noteCitations(for: client, proposal: proposal)
        return Pending(registry: registry, client: client, book: book, proposal: proposal, citations: citations)
    }

    @Test("核准只新增本机草稿，撤销客户端后仍可手动另存至可写库")
    func saveCopy() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let destination = try #require(model.writable.first?.library)
            let entry = try pending(in: model)
            let source = try #require(entry.book.documents.first)
            let link = Policy.documentLink(library: entry.book.id, document: source.id)
            #expect(try DraftStore.load(home: model.files.home).items.isEmpty)
            try await entry.approve(in: model)
            let record = try #require(try DraftStore.load(home: model.files.home).items.first)
            #expect(model.drafts?.items == [record])
            #expect(record.id != entry.proposal.id && record.libraryID != entry.book.id)
            #expect(MCPNoteDraft.isApproved(record) && QuickCaptureStore.isDetached(record))
            #expect(record.libraryName.contains(entry.client.name) && record.title == Sample.edited)
            #expect(record.body.hasPrefix(Sample.text) && record.body.contains(link))
            #expect(try entry.state().proposals.isEmpty)
            #expect(try LibraryStore.load(at: destination.root).revision == destination.revision)
            try entry.registry.remove(entry.client)
            model.panel = .drafts(nil)
            try await model.continueDraft(record, asCopyIn: destination.id)
            let editor = try #require(model.activeEditor)
            #expect(editor.asCopy && editor.input.body.utf8.elementsEqual(record.body.utf8))
            try #require(await editor.finish(.save))
            let saved = try #require(try LibraryStore.load(at: destination.root).documents.first)
            #expect(saved.id != record.id && saved.body.utf8.elementsEqual(record.body.utf8))
            #expect(try LibraryStore.load(at: entry.book.root).revision == entry.book.revision)
        }
    }

    @Test("含无原件图片的提案停留在审核框，改为代码示例后可核准并另存")
    func detachedImage() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let entry = try pending(in: model, body: Sample.image)
            do {
                try await entry.approve(in: model, body: entry.proposal.body)
                Issue.record("未拦截缺失原件的图片")
            } catch let problem as Problem {
                #expect(problem.message == MCPNoteDraft.missingImage.message)
            }
            #expect(try entry.state().proposals == [entry.proposal])
            #expect(try DraftStore.load(home: model.files.home).items.isEmpty)
            try await entry.approve(in: model, body: Sample.fencedImage)
            #expect(try entry.state().proposals.isEmpty)
            let record = try #require(try DraftStore.load(home: model.files.home).items.first)
            #expect(record.body.hasPrefix(Sample.fencedImage))
            #expect(try record.preparingCopy(from: nil) == record)
        }
    }

    @Test("草稿落盘后回执异常，工作区仍采纳。仅允许逐字节一致的核准重试")
    func interruptedReceipt() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let home = model.files.home
            let entry = try pending(in: model)
            let draft = MCPNoteDraft(proposal: entry.proposal, title: Sample.edited, body: Sample.text,
                                     citations: entry.citations, client: entry.client)
            do {
                try await model.editors.saveApprovedNote(draft, home: home) { insert in
                    try entry.registry.consumeNote(entry.proposal, for: entry.client, approving: entry.citations) {
                        try insert($0)
                        throw DraftPolicy.stale
                    }
                }
                Issue.record("未报告回执失败")
            } catch let problem as Problem {
                #expect(problem.message == MCPNoteDraft.receiptPending.message)
            }
            let record = try #require(try DraftStore.load(home: home).items.first)
            #expect(model.drafts?.items == [record])
            let url = home.appending(path: DraftPolicy.file)
            let bytes = try Data(contentsOf: url)
            await #expect(throws: Problem.self) { try await entry.approve(in: model, body: Sample.equivalent) }
            #expect(try entry.state().proposals == [entry.proposal])
            try await entry.approve(in: model)
            #expect(try entry.state().proposals.isEmpty)
            #expect(model.drafts?.items == [record])
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test("外部草稿写入优先，核准不覆盖、不核销")
    func staleDraft() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let entry = try pending(in: model)
            let id = try await QuickCaptureStore.save(Sample.other, as: .thought, in: model)
            let home = model.files.home
            let disk = try DraftStore.load(home: home)
            _ = try disk.removing(id)
            await #expect(throws: Problem.self) { try await entry.approve(in: model) }
            #expect(try DraftStore.load(home: home).items.isEmpty)
            #expect(try entry.state().proposals == [entry.proposal])
        }
    }

    @Test("拒绝丢失或替换来源、编辑正文超限及撤权前的陈旧审核")
    func invalidReview() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let entry = try pending(in: model)
            let reference = try #require(entry.citations.first)
            let altered = MCPAccess.ProposalCitation(source: reference.source, title: Sample.other)
            let full = String(repeating: Sample.letter, count: MCPAccess.NoteProposal.bodyBytes)
            await #expect(throws: Problem.self) { try await entry.approve(in: model, references: []) }
            await #expect(throws: Problem.self) { try await entry.approve(in: model, references: [altered]) }
            await #expect(throws: Problem.self) { try await entry.approve(in: model, body: full + Sample.letter) }
            let state = try entry.state()
            #expect(state.proposals == [entry.proposal])
            try entry.registry.configureNotes(for: entry.client, library: entry.book.id,
                                              replacing: state, enabled: false)
            await #expect(throws: Problem.self) { try await entry.approve(in: model) }
            #expect(try DraftStore.load(home: model.files.home).items.isEmpty)
        }
    }

    @Test("相同请求按客户端和授权代次独立去重，本机附加来源不占用提案正文限额")
    func draftIdentity() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let entry = try pending(in: model)
            let home = model.files.home
            let store = try DraftStore.load(home: home)
            let full = String(repeating: Sample.letter, count: MCPAccess.NoteProposal.bodyBytes)
            func record(_ proposal: MCPAccess.NoteProposal, _ client: MCPAccess.Client) throws -> DraftRecord {
                let draft = MCPNoteDraft(proposal: proposal, title: Sample.edited, body: full,
                                         citations: entry.citations, client: client)
                return try draft.record(in: store, home: home)
            }
            let other = try entry.registry.issue(name: Sample.otherClient).client
            let proposal = entry.proposal
            let renewed = try MCPAccess.NoteProposal(id: proposal.id, grant: UUID(), library: proposal.library,
                                                      revision: proposal.revision, title: proposal.title,
                                                      body: proposal.body, sources: proposal.sources)
            let original = try record(proposal, entry.client)
            #expect(try record(proposal, other).id != original.id)
            #expect(try record(renewed, entry.client).id != original.id)
            #expect(original.body.utf8.count > MCPAccess.NoteProposal.bodyBytes)
            try await entry.approve(in: model, body: full)
            let stored = try #require(try DraftStore.load(home: home).items.first)
            #expect(stored.id == original.id && stored.body.utf8.elementsEqual(original.body.utf8))
        }
    }
}
