import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("MCP 笔记收件记录与本机审核")
struct MCPNoteInboxTests {
    private typealias Registry = MCPAccess.Registry
    private typealias Proposal = MCPAccess.NoteProposal
    private typealias Citation = MCPAccess.ProposalCitation

    private enum Sample {
        static let folderMode = 0o700, fileMode = 0o600
        static let client = "合成笔记客户端", library = "合成笔记库", source = "合成来源库"
        static let title = "合成笔记标题", body = "合成正文 Café", changed = "修订后的合成正文"
        static let plan = Data("合成计划来源".utf8), project = "合成项目"
        static let corrupt = Data("损坏的记录".utf8)
    }

    private struct Inbox {
        let registry: Registry
        let client: MCPAccess.Client
        let key: MCPAccess.Key
        let book: Library

        var file: URL {
            registry.home.appending(path: MCPAccess.NoteFile.name(client: client.id, library: book.id))
        }

        func state() throws -> MCPAccess.NoteState {
            try registry.noteState(for: client, library: book.id)
        }

        func enable() throws -> UUID {
            try registry.configureNotes(for: client, library: book.id, replacing: state(), enabled: true)
            return try #require(try state().generation)
        }

        func proposal(grant: UUID, id: UUID = UUID(), body: String = Sample.body,
                      sources: [MCPAccess.ProposalSource]? = nil) throws -> Proposal {
            try Proposal(id: id, grant: grant, library: book.id, revision: book.revision,
                         title: Sample.title, body: body, sources: sources)
        }
    }

    private func current(_ registry: Registry, id: UUID) throws -> MCPAccess.Client {
        try #require(try registry.catalog().clients.first { $0.id == id })
    }

    private func isolated(_ work: (Inbox) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: Sample.folderMode])
        defer { try? fs.removeItem(at: home) }
        let registry = Registry(home: home)
        let issued = try registry.issue(name: Sample.client)
        let key = try #require(MCPAccess.Key(issued.token))
        let book = try LibraryStore.create(at: home.appending(path: Sample.library), name: Sample.library)
        try registry.allow(book, for: issued.client)
        try work(Inbox(registry: registry, client: current(registry, id: issued.client.id), key: key, book: book))
    }

    @Test("审核写入失败时原记录不变，重试成功后只保留去重回执")
    func retryApproval() throws {
        enum Failure: Error { case save }
        try isolated { inbox in
            let item = try inbox.proposal(grant: inbox.enable())
            let registry = inbox.registry
            try registry.authorize(inbox.key).submitNote(item)
            let pending = try inbox.state()
            let raw = try Data(contentsOf: inbox.file)
            let reviewed = try registry.noteCitations(for: inbox.client, proposal: item)
            #expect(reviewed.isEmpty)
            #expect(throws: Failure.self) {
                try registry.consumeNote(item, for: inbox.client, approving: reviewed) { _ in throw Failure.save }
            }
            #expect(try inbox.state() == pending)
            #expect(try Data(contentsOf: inbox.file) == raw)

            let peer = Registry(home: registry.home)
            var saved = false
            try peer.consumeNote(item, for: inbox.client, approving: reviewed) { _ in
                #expect(!saved)
                saved = true
            }
            #expect(saved)
            let consumed = try inbox.state()
            #expect(consumed.proposals.isEmpty && consumed.generation == item.grant)
            let receipt = try Data(contentsOf: inbox.file)
            for value in [item.title, item.body] { #expect(receipt.range(of: Data(value.utf8)) == nil) }
            try registry.authorize(inbox.key).submitNote(item)
            #expect(try inbox.state() == consumed)
            #expect(throws: Problem.self) {
                try registry.consumeNote(item, for: inbox.client, approving: reviewed) { _ in
                    Issue.record("已处理的提案不能再次写入")
                }
            }
            let altered = try inbox.proposal(grant: item.grant, id: item.id,
                                             body: item.body.decomposedStringWithCanonicalMapping)
            #expect(throws: Problem.self) { try registry.authorize(inbox.key).submitNote(altered) }
            #expect(try Data(contentsOf: inbox.file) == receipt)
        }
    }

    @Test("其他进程提交后旧预览不可撤销，撤回再授权不能复用首次预览或已排队请求")
    func staleSetupAndQueuedRequests() throws {
        try isolated { inbox in
            let registry = inbox.registry
            let peer = Registry(home: registry.home)
            let initial = try inbox.state()
            #expect(initial.generation == nil && !initial.damaged && initial.proposals.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: inbox.file.path))
            let grant = try inbox.enable()
            let preview = try inbox.state()
            let queued = try registry.authorize(inbox.key)
            #expect(try queued.noteTargets() == [inbox.book.id: grant])
            let item = try inbox.proposal(grant: grant)
            try peer.authorize(inbox.key).submitNote(item)
            #expect(throws: Problem.self) {
                try registry.configureNotes(for: inbox.client, library: inbox.book.id, replacing: preview, enabled: false)
            }
            #expect(try inbox.state().proposals == [item])
            try peer.configureNotes(for: inbox.client, library: inbox.book.id, replacing: inbox.state(), enabled: false)
            #expect(throws: Problem.self) {
                try registry.configureNotes(for: inbox.client, library: inbox.book.id, replacing: initial, enabled: true)
            }
            let fresh = try inbox.proposal(grant: inbox.enable(), id: item.id)
            #expect(fresh.grant != grant)
            #expect(throws: Problem.self) { try queued.validateForDelivery() }
            #expect(throws: Problem.self) { try queued.submitNote(fresh) }
            #expect(throws: Problem.self) { try registry.authorize(inbox.key).submitNote(item) }
            try registry.authorize(inbox.key).submitNote(fresh)
            #expect(throws: Problem.self) { try registry.consumeNote(item, for: inbox.client, approving: nil) { _ in } }
            #expect(try inbox.state().proposals == [fresh])
        }
    }

    @Test("入队时仅记录文件身份，首次读取目标前撤回并重授不会升级旧请求")
    func queuedDiscoveryCannotAdoptRegrant() throws {
        try isolated { inbox in
            let original = try inbox.enable()
            let queued = try inbox.registry.authorize(inbox.key)
            try #require(try queued.pinNoteTargets())

            let peer = Inbox(registry: Registry(home: inbox.registry.home), client: inbox.client,
                             key: inbox.key, book: inbox.book)
            try peer.registry.configureNotes(for: peer.client, library: peer.book.id,
                                             replacing: peer.state(), enabled: false)
            let fresh = try peer.enable()
            #expect(fresh != original)
            do {
                let targets = try queued.noteTargets()
                #expect(targets.isEmpty)
            } catch is Problem {
                // Rejecting a stale request also prevents disclosure of the replacement grant.
            }
            let current = try inbox.registry.authorize(inbox.key)
            try #require(try current.pinNoteTargets())
            #expect(try current.noteTargets() == [inbox.book.id: fresh])
            try current.validateForDelivery()
        }
    }

    @Test("换发凭据或撤回再授予同库读权限后，不继承旧笔记权限及待审正文")
    func invalidatedClient() throws {
        try isolated { inbox in
            let registry = inbox.registry
            let item = try inbox.proposal(grant: inbox.enable())
            try registry.authorize(inbox.key).submitNote(item)
            let issued = try registry.issue(name: inbox.client.name, replacing: inbox.client)
            let key = try #require(MCPAccess.Key(issued.token))
            let rotated = Inbox(registry: registry, client: issued.client, key: key, book: inbox.book)
            #expect(!FileManager.default.fileExists(atPath: inbox.file.path))
            #expect(throws: Problem.self) { try inbox.state() }
            #expect(throws: Problem.self) { try registry.authorize(inbox.key) }
            #expect(try rotated.state().generation == nil)
            #expect(throws: Problem.self) { try registry.authorize(key).submitNote(item) }
            let second = try rotated.proposal(grant: rotated.enable())
            try registry.authorize(key).submitNote(second)
            try registry.revoke(id: inbox.book.id, for: rotated.client)
            #expect(!FileManager.default.fileExists(atPath: rotated.file.path))
            try registry.allow(inbox.book, for: current(registry, id: rotated.client.id))
            let restored = try current(registry, id: rotated.client.id)
            let state = try registry.noteState(for: restored, library: inbox.book.id)
            #expect(state.generation == nil && !state.damaged && state.proposals.isEmpty)
            #expect(throws: Problem.self) { try registry.authorize(key).submitNote(second) }
        }
    }

    @Test("收件记录损坏或被内容完全相同的新文件替换时，须重新核对并撤销")
    func damagedRecord() throws {
        try isolated { inbox in
            let registry = inbox.registry
            let item = try inbox.proposal(grant: inbox.enable())
            try registry.authorize(inbox.key).submitNote(item)
            let preview = try inbox.state()
            let bytes = try Data(contentsOf: inbox.file)
            try bytes.write(to: inbox.file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: Sample.fileMode], ofItemAtPath: inbox.file.path)
            let replaced = try inbox.state()
            #expect(replaced.damaged && replaced.proposals.isEmpty && replaced.generation == nil)
            #expect(throws: Problem.self) {
                try registry.configureNotes(for: inbox.client, library: inbox.book.id, replacing: preview, enabled: false)
            }
            try Sample.corrupt.write(to: inbox.file)
            let damaged = try inbox.state()
            #expect(damaged.damaged && damaged.proposals.isEmpty && damaged.generation == nil)
            #expect(try registry.authorize(inbox.key).noteTargets().isEmpty)
            #expect(throws: Problem.self) { try registry.authorize(inbox.key).submitNote(item) }
            #expect(throws: Problem.self) {
                try registry.configureNotes(for: inbox.client, library: inbox.book.id, replacing: replaced, enabled: false)
            }
            #expect(throws: Problem.self) {
                try registry.configureNotes(for: inbox.client, library: inbox.book.id, replacing: damaged, enabled: true)
            }
            #expect(try Data(contentsOf: inbox.file) == Sample.corrupt)
            try registry.configureNotes(for: inbox.client, library: inbox.book.id, replacing: damaged, enabled: false)
            let off = try inbox.state()
            #expect(!off.damaged && off.generation == nil && off.proposals.isEmpty)
            #expect(try inbox.enable() != item.grant)
        }
    }

    @Test("跨库引用的预览标题或原文版本变化后禁止核准，仍允许拒绝")
    func staleCitation() throws {
        try isolated { initial in
            let registry = initial.registry
            let empty = try LibraryStore.create(at: registry.home.appending(path: Sample.source), name: Sample.source)
            var document = Document(title: Sample.source, body: Sample.body)
            let book = try LibraryStore.save(document, in: empty)
            try registry.allow(book, for: initial.client)
            let client = try current(registry, id: initial.client.id)
            let inbox = Inbox(registry: registry, client: client, key: initial.key, book: initial.book)
            let source = MCPAccess.ProposalSource(library: book.id, document: document.id, revision: book.revision)
            let item = try inbox.proposal(grant: inbox.enable(), sources: [source])
            try registry.authorize(inbox.key).submitNote(item)
            let reviewed = try registry.noteCitations(for: client, proposal: item)
            #expect(reviewed == [Citation(source: source, title: document.title)])
            func denyApproval(_ citations: [Citation]) throws {
                #expect(throws: Problem.self) {
                    try registry.consumeNote(item, for: client, approving: citations) { _ in
                        Issue.record("来源未核实，不得进入写入回调")
                    }
                }
                #expect(try inbox.state().proposals == [item])
            }
            try denyApproval([Citation(source: source, title: Sample.changed)])
            document.body = Sample.changed
            let updated = try LibraryStore.save(document, in: book)
            #expect(updated.revision != book.revision)
            #expect(throws: Problem.self) { try registry.noteCitations(for: client, proposal: item) }
            try denyApproval(reviewed)
            try registry.consumeNote(item, for: client, approving: nil) { _ in
                Issue.record("拒绝已过期的提案不得调用写入回调")
            }
            #expect(try inbox.state().proposals.isEmpty)
            #expect(try LibraryStore.load(at: inbox.book.root).revision == inbox.book.revision)
        }
    }

    @Test("笔记授权开关保留既有计划快照、在途读取与待审核任务")
    func independentPlan() throws {
        try isolated { inbox in
            let registry = inbox.registry
            let source = registry.home.appending(path: Policy.PlanSource.file)
            try Sample.plan.write(to: source)
            try FileManager.default.setAttributes([.posixPermissions: Sample.fileMode], ofItemAtPath: source.path)
            let project = MCPAccess.PlanExport.Project(id: UUID(), title: Sample.project, summary: nil)
            let content = try MCPAccess.PlanExport(projects: [project], tasks: [])
            let snapshot = try registry.publishPlan(content, capabilities: [.proposals], for: inbox.client,
                                                    replacing: registry.planSlot(for: inbox.client))
            let slot = try registry.planSlot(for: inbox.client)
            let task = try MCPAccess.PlanProposal(id: UUID(), revision: snapshot.grant.generation,
                                                   project: project.id, title: Sample.title)
            try registry.authorize(inbox.key).submitProposal(task)
            let queued = try registry.authorize(inbox.key)
            #expect(try queued.plan() == snapshot)
            for enabled in [true, false] {
                try registry.configureNotes(for: inbox.client, library: inbox.book.id,
                                            replacing: inbox.state(), enabled: enabled)
                try queued.validateForDelivery()
                #expect(try registry.currentPlan(for: inbox.client) == snapshot)
                #expect(try registry.pendingProposals(for: inbox.client, at: slot) == [task])
            }
            #expect(try Data(contentsOf: source) == Sample.plan)
        }
    }
}
