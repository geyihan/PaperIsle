import SwiftUI
import Testing
import IsleCore
@testable import IsleStorage
@testable import PaperIsle

@Suite("MCP 笔记提案审核")
@MainActor
struct MCPNotePaneTests {
    private typealias Proposal = MCPAccess.NoteProposal
    private typealias Source = MCPAccess.ProposalSource
    private typealias Citation = MCPAccess.ProposalCitation

    private enum Sample {
        static let client = "合成笔记客户端", title = "Café", alternate = "Cafe\u{301}"
        static let text = "[示例](https://example.invalid)\n\n**原文**"
        static let edit = "本机修改", duplicate = "同名来源"
        static let whitespace = " \n\t", control = "\u{00}", newline = "\n", glyph = "字"
        static let panel = CGSize(width: 788, height: 566)
        static let row = CGSize(width: 500, height: 96)
    }

    private func proposal(_ sources: [Source]? = nil) throws -> Proposal {
        try Proposal(id: UUID(), grant: UUID(), library: UUID(), revision: UUID(),
                     title: Sample.title, body: Sample.text, sources: sources)
    }

    @Test("无来源也要核验目标库，撤销核验保留本地修改")
    func noSourcesStillRequiresVerification() throws {
        let original = try proposal()
        var draft = MCPNoteReview(original)
        #expect(!draft.dirty)
        #expect(draft.valid)
        #expect(!draft.canApprove)
        try draft.verify([])
        #expect(draft.canApprove)
        draft.title = Sample.alternate
        #expect(draft.title == original.title)
        #expect(draft.dirty)
        draft.title = original.title
        #expect(!draft.dirty)
        draft.body = Sample.edit
        draft.invalidate()
        #expect(!draft.canApprove)
        #expect(draft.dirty)
        try draft.verify([])
        #expect(draft.canApprove)
        #expect(draft.proposal == original)
        #expect(draft.body == Sample.edit)
    }

    @Test("核准前重新检查标题、空白、控制字符和正文 UTF-8 上限")
    func localInputMatchesStorageLimits() throws {
        let original = try proposal()
        var draft = MCPNoteReview(original)
        try draft.verify([])
        for value in [String(), Sample.whitespace, Sample.edit + Sample.newline + Sample.title,
                      String(repeating: Sample.glyph, count: Proposal.titleLimit + 1)] {
            draft.title = value
            #expect(!draft.canApprove)
        }
        draft.title = Sample.edit
        let tooMany = Proposal.bodyBytes / Sample.glyph.utf8.count + 1
        for value in [String(), Sample.whitespace, Sample.edit + Sample.control,
                      String(repeating: Sample.glyph, count: tooMany)] {
            draft.body = value
            #expect(!draft.canApprove)
        }
        draft.body = String(repeating: Sample.glyph, count: tooMany - 1)
        #expect(draft.canApprove)
        #expect(draft.proposal == original)
    }

    @Test("同名来源按库、文章、版本和顺序匹配，核验失败清除上次结果")
    func sourceIdentityAndOrder() throws {
        let first = Source(library: UUID(), document: UUID(), revision: UUID())
        let second = Source(library: UUID(), document: first.document, revision: first.revision)
        let stale = Source(library: first.library, document: first.document, revision: UUID())
        var draft = MCPNoteReview(try proposal([first, second]))
        let a = Citation(source: first, title: Sample.duplicate)
        let b = Citation(source: second, title: Sample.duplicate)
        let changed = Citation(source: stale, title: Sample.duplicate)
        for invalid: [Citation] in [[], [a], [b, a], [changed, b], [a, a]] {
            try draft.verify([a, b])
            #expect(draft.canApprove)
            #expect(throws: Problem.self) { try draft.verify(invalid) }
            #expect(draft.citations == nil)
            #expect(!draft.canApprove)
        }
    }

    @Test("程序化切页与关闭不能丢失正在审核的输入，处理后恢复原有切页行为")
    func protectedReview() async throws {
        try await SOPFixture.run { model, _ in
            model.panel = .mcp
            model.mcpReviewPending = true
            model.panel = .create
            #expect(model.panel?.id == Panel.mcp.id)
            model.panel = nil
            #expect(model.panel?.id == Panel.mcp.id)
            model.mcpReviewPending = false
            model.panel = .create
            #expect(model.panel?.id == Panel.create.id)
            model.panel = nil
            #expect(model.panel == nil)
        }
    }

    @Test("打开面板不会授予权限，列表摘录和同名来源能放入现有窗口")
    func openingPanelIsReadOnly() async throws {
        try await SOPFixture.run { model, entry in
            let registry = MCPAccess.Registry(home: model.files.home)
            let empty = try registry.issue(name: Sample.client).client
            try registry.allow(entry.library, for: empty)
            let granted = try #require(try registry.catalog().clients.first)
            let original = try registry.noteState(for: granted, library: entry.library.id)
            #expect(original.generation == nil)
            for scheme in [ColorScheme.light, .dark] {
                for client in [empty, granted] {
                    let pane = MCPNotePane(model: model, client: client, registry: registry) {}
                    let view = NSHostingView(rootView: pane.environment(\.colorScheme, scheme)
                        .frame(width: Sample.panel.width, height: Sample.panel.height))
                    view.layoutSubtreeIfNeeded()
                    #expect(view.fittingSize == Sample.panel)
                }
                let names = Array(repeating: Sample.duplicate, count: Source.limit)
                let row = VStack {
                    MCPNoteLabel(title: Sample.title, excerpt: Sample.text, count: names.count)
                    MCPNoteSources(names: names)
                }
                let view = NSHostingView(rootView: row.environment(\.colorScheme, scheme)
                    .frame(width: Sample.row.width, height: Sample.row.height))
                view.layoutSubtreeIfNeeded()
                #expect(view.fittingSize == Sample.row)
            }
            #expect(try registry.noteState(for: granted, library: entry.library.id) == original)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }
}
