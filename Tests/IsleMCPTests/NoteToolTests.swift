import Darwin
import Foundation
import Testing
import IsleCore
@testable import IsleStorage
@testable import IsleMCP

@Suite("MCP 笔记提案发现、提交和撤权")
struct NoteToolTests {
    private typealias Source = MCPAccess.ProposalSource

    // Keep these names independent of the implementation to catch wire incompatibilities.
    private enum Wire {
        static let list = "tools/list", call = "tools/call", tools = "tools", arguments = "arguments"
        static let rpc = "jsonrpc", method = "method", id = "id", params = "params", meta = "_meta"
        static let result = "result", error = "isError", content = "content"
        static let targets = "list_note_targets", submit = "submit_note_proposal"
        static let request = "request_id", grant = "grant_id", body = "body", accepted = "accepted"
        static let document = "document_id", path = "path"
        static let schema = "inputSchema", properties = "properties", required = "required"
        static let extras = "additionalProperties", annotations = "annotations", readOnly = "readOnlyHint"
        static let fields: Set<String> = [request, grant, ToolResult.library, ToolResult.revision, ToolResult.title, body]
        static let noteTools: Set<String> = [targets, submit]
    }

    private enum Sample {
        static let library = "提案目标库", reference = "第二资料库", folder = "授权目录"
        static let document = "合成资料甲", other = "合成资料乙", hidden = "未授权的合成资料"
        static let title = "合成笔记提案", paragraph = "第一段合成正文", body = paragraph + "\n\n- 合成列表"
        static let client = "合成客户端甲", peer = "合成客户端乙", edited = "变更后的合成正文"
        static let blank = " \t ", invalid = "invalid", character = "x", multibyte = "字", control = "a\u{0}b"
        static let plan = Data("合成计划".utf8), project = "合成项目"
        static let one = 1, directoryMode = 0o700, fileMode = 0o600
    }

    private struct Books {
        let target: Library
        let reference: Library
        let folder = LibraryFolder(name: Sample.folder)
        let visible: Document
        let hidden = Document(title: Sample.hidden, body: Sample.hidden)
        let other = Document(title: Sample.other, body: Sample.other)

        init(home: URL) throws {
            visible = Document(title: Sample.document, body: Sample.document, folderID: folder.id)
            var book = try LibraryStore.create(at: home.appending(path: Sample.library), name: Sample.library)
            book = try LibraryStore.organize(.create(folder), in: book)
            book = try LibraryStore.save(visible, in: book)
            target = try LibraryStore.save(hidden, in: book)
            let second = try LibraryStore.create(at: home.appending(path: Sample.reference), name: Sample.reference)
            reference = try LibraryStore.save(other, in: second)
        }

        var source: Object { citation(target, visible) }
        var second: Object { citation(reference, other) }

        private func citation(_ book: Library, _ document: Document) -> Object {
            [ToolResult.library: book.id.uuidString, Wire.document: document.id.uuidString,
             ToolResult.revision: book.revision.uuidString]
        }

        func proposal(grant: UUID, id: UUID = UUID()) -> Object {
            [Wire.request: id.uuidString, Wire.grant: grant.uuidString, ToolResult.library: target.id.uuidString,
             ToolResult.revision: target.revision.uuidString, ToolResult.title: Sample.title, Wire.body: Sample.body]
        }
    }

    private struct Host {
        let registry: MCPAccess.Registry
        let books: Books
        let client: MCPAccess.Client
        let key: MCPAccess.Key

        init(_ registry: MCPAccess.Registry, books: Books, name: String = Sample.client) throws {
            self.registry = registry
            self.books = books
            let issued = try registry.issue(name: name)
            key = try #require(MCPAccess.Key(issued.token))
            func current() throws -> MCPAccess.Client {
                try #require(try registry.catalog().clients.first { $0.id == issued.client.id })
            }
            try registry.allow(books.target, for: issued.client, folderIDs: [books.folder.id])
            try registry.allow(books.reference, for: current())
            client = try current()
        }

        func state() throws -> MCPAccess.NoteState {
            try registry.noteState(for: client, library: books.target.id)
        }

        func configure(_ enabled: Bool) throws {
            try registry.configureNotes(for: client, library: books.target.id, replacing: state(), enabled: enabled)
        }

        func enable() throws -> UUID {
            try configure(true)
            return try #require(try state().generation)
        }

        func message(_ method: String, params: Object = [:], anonymous: Bool = false,
                     beforeDelivery: (() throws -> Void)? = nil) throws -> Object {
            var fields = params
            fields[Wire.meta] = [ProtocolConfig.versionKey: ProtocolConfig.modern,
                                 ProtocolConfig.capabilitiesKey: Object()] as Object
            let frame: Object = [Wire.rpc: ProtocolConfig.rpc, Wire.id: Sample.one,
                                 Wire.method: method, Wire.params: fields]
            let lock = NSLock()
            var sent: Data?
            let calls = Calls { reply, check in
                do {
                    try beforeDelivery?()
                    let data = try Output.frame(reply, check: check)
                    lock.withLock { sent = data }
                } catch { Issue.record("笔记提案交付复核失败") }
            }
            var session = Session(key: anonymous ? nil : key, registry: registry)
            let reply: Object
            if let direct = session.handle(try ToolResult.encode(frame), calls: calls) {
                reply = direct
            } else {
                calls.drain()
                let data = try #require(lock.withLock { sent })
                reply = try #require(try JSONSerialization.jsonObject(with: data) as? Object)
            }
            return try #require(reply[Wire.result] as? Object)
        }

        func tools(anonymous: Bool = false, beforeDelivery: (() throws -> Void)? = nil) throws -> [Object] {
            let result = try message(Wire.list, anonymous: anonymous, beforeDelivery: beforeDelivery)
            return try #require(result[Wire.tools] as? [Object])
        }

        func names(anonymous: Bool = false, beforeDelivery: (() throws -> Void)? = nil) throws -> Set<String> {
            let items = try tools(anonymous: anonymous, beforeDelivery: beforeDelivery)
            return Set(items.compactMap { $0[ToolResult.name] as? String })
        }

        @discardableResult
        func call(_ tool: String, _ args: Object = [:], denied: Bool = false,
                  beforeDelivery: (() throws -> Void)? = nil) throws -> Object {
            let result = try message(Wire.call, params: [ToolResult.name: tool, Wire.arguments: args],
                                     beforeDelivery: beforeDelivery)
            try #require(result[Wire.error] as? Bool == denied)
            let content = try #require(result[Wire.content] as? [Object])
            try #require(content.count == Sample.one)
            let text = try #require(content.first?[ToolResult.text] as? String)
            if Wire.noteTools.contains(tool) {
                for value in [Sample.document, Sample.hidden, Sample.title, Sample.paragraph, Sample.library,
                              Sample.reference, registry.home.path, client.digest] {
                    #expect(!text.contains(value))
                }
            }
            if denied { return [:] }
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
        }

        func receipt(_ fields: Object, id: UUID) throws {
            let result = try call(Wire.submit, fields)
            #expect(Set(result.keys) == [Wire.request, Wire.accepted])
            #expect(result[Wire.request] as? String == id.uuidString)
            #expect(result[Wire.accepted] as? Bool == true)
        }
    }

    private func isolated(_ work: (Host) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: Sample.directoryMode])
        var info = stat()
        let status = lstat(home.path, &info)
        try #require(status == .zero && info.st_mode & S_IFMT == S_IFDIR)
        let identity = LibraryFiles.Identity(info)
        defer {
            if identity.matches(AT_FDCWD, name: home.path) {
                do { try fs.removeItem(at: home) }
                catch { Issue.record("无法清理笔记路由测试目录") }
            } else { Issue.record("笔记路由测试目录身份已变化，跳过清理") }
        }
        try work(Host(MCPAccess.Registry(home: home), books: Books(home: home)))
    }

    @Test("仅按客户端显式授权发现工具，目标不含路径，计划授权独立生效")
    func discovery() throws {
        try isolated { host in
            let peer = try Host(host.registry, books: host.books, name: Sample.peer)
            #expect(try host.names() == MCPContract.tools)
            try host.call(Wire.targets, denied: true)
            let grant = try host.enable()
            #expect(try host.names(anonymous: true) == MCPContract.tools)
            #expect(try peer.names() == MCPContract.tools)
            #expect(try host.names() == MCPContract.tools.union(Wire.noteTools))
            let tools = try host.tools()
            for tool in Wire.noteTools {
                let definition = try #require(tools.first { $0[ToolResult.name] as? String == tool })
                let schema = try #require(definition[Wire.schema] as? Object)
                let properties = try #require(schema[Wire.properties] as? Object)
                let annotations = try #require(definition[Wire.annotations] as? Object)
                let writes = tool == Wire.submit
                #expect(schema[Wire.extras] as? Bool == false)
                #expect(annotations[Wire.readOnly] as? Bool == !writes)
                let required = Set(schema[Wire.required] as? [String] ?? [])
                #expect(required == (writes ? Wire.fields : []))
                #expect(Set(properties.keys) == (writes ? Wire.fields.union([ToolResult.sources]) : []))
            }
            let targets = try host.call(Wire.targets)
            let rows = try #require(targets[ToolResult.items] as? [[String: String]])
            #expect(rows == [[ToolResult.library: host.books.target.id.uuidString, Wire.grant: grant.uuidString]])
            let libraries = try host.call(LibraryTool.libraries.rawValue)
            let books = try #require(libraries[ToolResult.items] as? [Object])
            let target = try #require(books.first { $0[ToolResult.library] as? String == host.books.target.id.uuidString })
            #expect(target[ToolResult.revision] as? String == host.books.target.revision.uuidString)

            let source = host.registry.home.appending(path: Policy.PlanSource.file)
            try Sample.plan.write(to: source)
            try FileManager.default.setAttributes([.posixPermissions: Sample.fileMode], ofItemAtPath: source.path)
            let project = MCPAccess.PlanExport.Project(id: UUID(), title: Sample.project, summary: nil)
            let export = try MCPAccess.PlanExport(projects: [project], tasks: [])
            _ = try host.registry.publishPlan(export, capabilities: [.proposals], for: host.client,
                                              replacing: host.registry.planSlot(for: host.client))
            let existing = MCPContract.tools.union([PlanTool.projects.rawValue, PlanTool.propose.rawValue])
            #expect(try host.names() == existing.union(Wire.noteTools))
            try host.configure(false)
            #expect(try host.names() == existing)
            #expect(try Data(contentsOf: source) == Sample.plan)
        }
    }

    @Test("跨库来源只进本机审核，重试不重复排队，拒绝和批准均不暴露审核结论", arguments: [false, true])
    func receiptAndAudit(approve: Bool) throws {
        try isolated { host in
            let books = host.books
            let id = UUID()
            var args = try books.proposal(grant: host.enable(), id: id)
            args[ToolResult.sources] = [books.source, books.second]
            try host.call(LibraryTool.libraries.rawValue)
            let history = host.registry.home.appending(path: MCPAudit.Rule.directory).appending(path: MCPAudit.Rule.file)
            let prior = try Data(contentsOf: history)
            try host.receipt(args, id: id)
            try host.receipt(args, id: id)
            var changed = args
            changed[Wire.body] = Sample.edited
            try host.call(Wire.submit, changed, denied: true)
            changed = args
            changed[ToolResult.sources] = [books.source]
            try host.call(Wire.submit, changed, denied: true)
            let state = try host.state()
            #expect(!state.damaged && state.proposals.count == Sample.one)
            let item = try #require(state.proposals.first)
            #expect(item.id == id && item.title == Sample.title && item.body == Sample.body)
            #expect(item.library == books.target.id && item.revision == books.target.revision)
            let primary = Source(library: books.target.id, document: books.visible.id, revision: books.target.revision)
            let secondary = Source(library: books.reference.id, document: books.other.id, revision: books.reference.revision)
            #expect(item.sources == [primary, secondary])
            let citations = try host.registry.noteCitations(for: host.client, proposal: item)
            #expect(citations == [.init(source: primary, title: Sample.document), .init(source: secondary, title: Sample.other)])
            try host.registry.consumeNote(item, for: host.client, approving: approve ? citations : nil) { _ in }
            try host.receipt(args, id: id)
            try host.call(Wire.submit, changed, denied: true)
            #expect(try host.state().proposals.isEmpty)
            for book in [books.target, books.reference] {
                let after = try LibraryStore.load(at: book.root)
                #expect(after.revision == book.revision)
                #expect(after.documents == book.documents)
            }

            #expect(try Data(contentsOf: history) == prior)
            let events = try MCPAudit.Store(home: host.registry.home).recent()
            let submissions = events.filter { $0.tool == Wire.submit && $0.clientID == host.client.id }
            #expect(submissions.contains { $0.outcome == .allowed })
            #expect(submissions.contains { $0.outcome == .denied || $0.outcome == .failed })
            let bytes = try JSONEncoder().encode(events)
            for value in [Sample.client, Sample.title, Sample.paragraph, Sample.library, Sample.document, id.uuidString,
                          books.visible.id.uuidString, books.target.id.uuidString, host.registry.home.path, host.client.digest] {
                #expect(bytes.range(of: Data(value.utf8)) == nil)
            }
        }
    }

    @Test("同库不同客户端不能互用授权，重新授权后旧请求不能借用新授权")
    func clientAndGeneration() throws {
        try isolated { host in
            let other = try Host(host.registry, books: host.books, name: Sample.peer)
            let original = try host.enable()
            let id = UUID()
            let args = host.books.proposal(grant: original, id: id)
            try other.call(Wire.submit, args, denied: true)
            let independent = try other.enable()
            #expect(independent != original)
            try other.call(Wire.submit, args, denied: true)
            #expect(try other.state().proposals.isEmpty)
            try host.configure(false)
            try host.call(Wire.submit, args, denied: true)
            let replacement = try host.enable()
            #expect(replacement != original)
            try host.call(Wire.submit, args, denied: true)
            #expect(try host.state().proposals.isEmpty)
            try host.receipt(host.books.proposal(grant: replacement, id: id), id: id)
            try other.receipt(host.books.proposal(grant: independent, id: id), id: id)
            #expect(try host.state().proposals.first?.grant == replacement)
            #expect(try other.state().proposals.first?.grant == independent)
            try host.registry.revoke(id: host.books.target.id, for: host.client)
            #expect(try host.names() == MCPContract.tools)
            try host.call(Wire.submit, host.books.proposal(grant: replacement), denied: true)
            #expect(try other.names() == MCPContract.tools.union(Wire.noteTools))
        }
    }

    @Test("提交前核验目标与来源当前修订，过期请求不会入队")
    func staleRevisions() throws {
        try isolated { host in
            let books = host.books
            let grant = try host.enable()
            var stale = books.proposal(grant: grant)
            stale[ToolResult.sources] = [books.second]
            var source = books.other
            source.body = Sample.edited
            let updated = try LibraryStore.save(source, in: books.reference)
            #expect(updated.revision != books.reference.revision)
            try host.call(Wire.submit, stale, denied: true)
            var target = books.visible
            target.body = Sample.edited
            let current = try LibraryStore.save(target, in: books.target)
            #expect(current.revision != books.target.revision)
            try host.call(Wire.submit, books.proposal(grant: grant), denied: true)
            #expect(try host.state().proposals.isEmpty)
            let id = UUID()
            var retry = books.proposal(grant: grant, id: id)
            retry[ToolResult.revision] = current.revision.uuidString
            try host.receipt(retry, id: id)
            #expect(try host.state().proposals.first?.revision == current.revision)
        }
    }

    @Test("拒绝多余、缺失、空白、格式错误、超限字段和越界来源")
    func strictFields() throws {
        try isolated { host in
            let books = host.books
            let args = try books.proposal(grant: host.enable())
            try host.call(Wire.targets, [Wire.path: Sample.invalid], denied: true)
            for key in Wire.fields {
                var missing = args
                missing[key] = nil
                try host.call(Wire.submit, missing, denied: true)
                var wrongType = args
                wrongType[key] = NSNull()
                try host.call(Wire.submit, wrongType, denied: true)
            }
            let overBytes = MCPAccess.NoteProposal.bodyBytes / Sample.multibyte.utf8.count + Sample.one
            let invalid: [(String, Any)] = [
                (Wire.request, Sample.invalid), (Wire.grant, Sample.invalid), (Wire.grant, UUID().uuidString),
                (ToolResult.library, Sample.invalid), (ToolResult.library, books.reference.id.uuidString),
                (ToolResult.revision, Sample.invalid), (ToolResult.revision, UUID().uuidString),
                (Wire.path, Sample.invalid), (ToolResult.title, Sample.blank), (ToolResult.title, Sample.body),
                (ToolResult.title, String(repeating: Sample.character, count: MCPAccess.NoteProposal.titleLimit + Sample.one)),
                (Wire.body, Sample.blank), (Wire.body, Sample.one), (Wire.body, Sample.control),
                (Wire.body, String(repeating: Sample.multibyte, count: overBytes)),
                (Wire.body, String(repeating: Sample.character, count: MCPAccess.NoteProposal.bodyLimit + Sample.one)),
                (ToolResult.sources, NSNull()), (ToolResult.sources, [Object]()), (ToolResult.sources, books.source)
            ]
            for (key, value) in invalid {
                var bad = args
                bad[key] = value
                try host.call(Wire.submit, bad, denied: true)
            }
            var hidden = books.source, extra = books.source, stale = books.source, unknown = books.second
            hidden[Wire.document] = books.hidden.id.uuidString
            extra[ToolResult.title] = Sample.document
            stale[ToolResult.revision] = UUID().uuidString
            unknown[ToolResult.library] = UUID().uuidString
            for sources in [[hidden], [extra], [stale], [unknown], [books.second, hidden], [books.source, books.source],
                            Array(repeating: books.source, count: Source.limit + Sample.one)] {
                var bad = args
                bad[ToolResult.sources] = sources
                try host.call(Wire.submit, bad, denied: true)
            }
            #expect(try host.state().proposals.isEmpty)
        }
    }

    @Test("交付前撤权时重新核验工具发现、可提交目标及回执")
    func deliveryRecheck() throws {
        try isolated { host in
            _ = try host.enable()
            #expect(try host.names(beforeDelivery: { try host.configure(false) }) == MCPContract.tools)
            _ = try host.enable()
            try host.call(Wire.targets, denied: true, beforeDelivery: { try host.configure(false) })
            let args = try host.books.proposal(grant: host.enable())
            try host.call(Wire.submit, args, denied: true, beforeDelivery: { try host.configure(false) })
            #expect(try host.names() == MCPContract.tools)
            _ = try host.enable()
            #expect(try host.state().proposals.isEmpty)
        }
    }

    @Test("审计目录不可用时禁止提交，修复后允许原请求重试")
    func auditFailure() throws {
        try isolated { host in
            let id = UUID()
            let args = try host.books.proposal(grant: host.enable(), id: id)
            let audit = host.registry.home.appending(path: MCPAudit.Rule.directory)
            try Sample.plan.write(to: audit, options: .withoutOverwriting)
            try host.call(Wire.submit, args, denied: true)
            #expect(try host.state().proposals.isEmpty)
            #expect(try Data(contentsOf: audit) == Sample.plan)
            try FileManager.default.removeItem(at: audit)
            try host.receipt(args, id: id)
            #expect(try host.state().proposals.count == Sample.one)
        }
    }
}
