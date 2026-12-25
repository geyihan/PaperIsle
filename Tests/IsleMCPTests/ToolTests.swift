import Foundation
import Testing
import IsleCore
@testable import IsleStorage
@testable import IsleMCP

// The process uses generation-bound readers. Only isolated tests supply
// unbound records for substituting arbitrary grant changes mid-request.
struct FixtureReader: AuthorizedLibraryReader {
    let grant: MCPAccess.Grant
    var id: UUID { grant.id }
    var imagePreviews: Bool { grant.imagePreviews }
    func load() throws -> Library { try grant.load() }
    func verifyRevision(_ revision: UUID) throws { try grant.verifyRevision(revision) }
    func loadImage(document: UUID, source: UUID, revision: UUID?) throws -> AuthorizedImage? {
        try LibraryStore.loadAuthorizedImage(grant, document: document, source: source, revision: revision)
    }
}

@Suite("纸屿 MCP 只读工具")
struct ToolTests {
    private struct Grant: AuthorizedLibraryReader {
        let id: UUID
        let imagePreviews = false
        let book: Library?
        private let currentRevision: UUID?
        init(_ book: Library?, id: UUID? = nil, currentRevision: UUID? = nil) {
            self.book = book
            self.id = id ?? book?.id ?? UUID()
            self.currentRevision = currentRevision ?? book?.revision
        }
        static func == (a: Self, b: Self) -> Bool { a.id == b.id }
        func load() throws -> Library {
            guard let book else { throw Problem("离线库路径不应出现在回执中") }
            return book
        }
        func loadImage(document: UUID, source: UUID, revision: UUID?) throws -> AuthorizedImage? {
            Issue.record("未授权图片时不应尝试打开原件")
            throw ToolFailure.unavailable
        }
        func verifyRevision(_ revision: UUID) throws {
            guard currentRevision == revision else { throw Problem("目录已变动，不能发送原结果") }
        }
    }

    private func book(_ documents: [Document] = [], folders: [LibraryFolder] = []) -> Library {
        Library(id: UUID(), name: "回归测试", revision: UUID(),
                root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                documents: documents, folders: folders)
    }

    private func text(_ result: Object, error: Bool) throws -> String {
        let rows = try #require(result["content"] as? [Object])
        #expect(rows.count == 1)
        #expect(result["isError"] as? Bool == error)
        #expect(rows.first?["type"] as? String == "text")
        let body = try #require(rows.first?["text"] as? String)
        #expect(body.utf8.count <= Policy.maxReply)
        return body
    }

    private func invoke(_ tool: LibraryTool, _ args: Object, _ grants: [Grant]) throws -> Object {
        let raw = try text(tool.call(args, grants: { grants }), error: false)
        for grant in grants {
            if let book = grant.book { #expect(!raw.contains(book.root.path)) }
        }
        return try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object)
    }

    private func items(_ page: Object) throws -> [Object] { try #require(page["items"] as? [Object]) }

    @Test("公开工具与参数边界一致，均为只读")
    func declarations() throws {
        let expected: Set = ["list_libraries", "list_folders", "list_topics", "search_knowledge", "get_topic", "get_source", "get_image"]
        #expect(MCPContract.tools == expected)
        #expect(Set(LibraryTool.allCases.map(\.rawValue)) == expected)
        for tool in LibraryTool.allCases {
            let data = tool.definition
            #expect(JSONSerialization.isValidJSONObject(data))
            let hints = try #require(data["annotations"] as? [String: Bool])
            #expect(hints["readOnlyHint"] == true)
            #expect(hints["destructiveHint"] == false)
            #expect(hints["openWorldHint"] == false)
            let schema = try #require(data["inputSchema"] as? Object)
            #expect(schema["additionalProperties"] as? Bool == false)
            let fields = try #require(schema["properties"] as? Object)
            #expect(fields["path"] == nil)
            if let limit = fields["limit"] as? Object {
                #expect(limit["maximum"] as? Int == ToolLimits.maxPage)
                #expect(limit["default"] as? Int == ToolLimits.page)
            }
        }
    }

    @Test("所有非法参数在读取授权前被拒绝")
    func earlyValidation() throws {
        let id = UUID().uuidString
        let invalid: [(LibraryTool, Object)] = [
            (.libraries, ["offset": 1]), (.topics, ["path": "外部目录"]),
            (.search, [:]), (.search, ["query": "  "]), (.search, ["query": "正常\n正文"]),
            (.search, ["query": String(repeating: "字", count: Policy.maxQuery + 1)]),
            (.search, ["query": "正常", "library_id": id + "\u{0}"]),
            (.search, ["query": "正常", "folder_id": id]), (.topics, ["revision": id]),
            (.topics, ["limit": true]), (.topics, ["offset": 1.0]), (.topics, ["offset": -1]),
            (.topics, ["limit": "1"]), (.topics, ["limit": NSNull()]), (.topics, ["limit": ToolLimits.maxPage + 1]),
            (.folders, [:]), (.folders, ["library_id": id, "parent_id": "invalid"]),
            (.topic, ["library_id": id, "topic_id": id, "length": 0]),
            (.topic, ["library_id": id, "topic_id": id, "length": ToolLimits.maxLength + 1]),
            (.source, ["library_id": id, "topic_id": id, "source_id": id, "segment": 0]),
            (.source, ["library_id": id, "topic_id": id, "source_id": id, "segment": Policy.maxSegments + 1]),
            (.image, ["library_id": id, "topic_id": id]),
            (.image, ["library_id": id, "topic_id": id, "source_id": ""]),
            (.image, ["library_id": id, "topic_id": id, "source_id": id, "segment": 1]),
            (.image, ["library_id": id, "topic_id": id, "source_id": id, "path": "outside.png"]),
            (.image, ["library_id": id, "topic_id": id, "source_id": id, "revision": NSNull()])
        ]
        var reads = 0
        for (tool, args) in invalid {
            let result = tool.call(args) { reads += 1; return [Grant]() }
            #expect(try text(result, error: true) == ToolFailure.params.rawValue)
        }
        #expect(reads == 0)
    }

    @Test("跨库区分同名同标识文档，离线库不透露位置")
    func libraryIdentity() throws {
        let doc = Document(title: "同名", body: "在第一本")
        var other = doc
        other.body = "在第二本"
        let a = book([doc]), b = book([other])
        let missing = Grant(nil), replaced = Grant(b, id: UUID())
        let grants = [Grant(a), missing, replaced, Grant(b)]
        let libraries = try invoke(.libraries, [:], grants)
        #expect(libraries["total"] as? Int == 2)
        #expect(libraries["unavailable_libraries"] as? Int == 2)
        let results = try invoke(.topics, ["limit": 1, "offset": 1], grants)
        let second = try #require(try items(results).first)
        #expect(second["library_id"] as? String == b.id.uuidString)
        #expect(second["folder_id"] is NSNull)
        #expect(second["link"] as? String == Policy.documentLink(library: b.id, document: doc.id))
        #expect(results["next_offset"] == nil)
        let detail = try invoke(.topic, ["library_id": b.id.uuidString.lowercased(), "topic_id": doc.id.uuidString], grants)
        #expect(detail["text"] as? String == other.body)
        for id in [missing.id, replaced.id, UUID()] {
            let denied = LibraryTool.topics.call(["library_id": id.uuidString], grants: { grants })
            #expect(try text(denied, error: true) == ToolFailure.unavailable.rawValue)
        }
    }

    @Test("没有授权时无结果，查询期间撤回必须丢弃已生成的正文")
    func revocation() throws {
        let doc = Document(title: "授权瞬间", body: "保密正文")
        let library = book([doc])
        let none = try invoke(.search, ["query": "正文"], [])
        #expect(try items(none).isEmpty)
        var reads = 0
        let denied = LibraryTool.topic.call(["library_id": library.id.uuidString, "topic_id": doc.id.uuidString]) {
            reads += 1
            return reads == 1 ? [Grant(library)] : []
        }
        #expect(reads == 2)
        #expect(try text(denied, error: true) == ToolFailure.changed.rawValue)
    }

    @Test("工具返回前复核每个已读库的修订，跨库分页也不返回移出授权目录前的结果")
    func recheckSnapshots() throws {
        let folder = LibraryFolder(name: "手册")
        let attachment = Source(name: "说明.txt", digest: "ignored", segments: [Segment(locator: "第一段", text: "说明")])
        let doc = Document(title: "说明", body: "不应返回", sources: [attachment], folderID: folder.id)
        let stale = book([doc], folders: [folder])
        let fresh = book([doc], folders: [folder])
        let grants = [Grant(fresh), Grant(stale, currentRevision: UUID())]
        let library: Object = ["library_id": stale.id.uuidString]
        var topic = library
        topic["topic_id"] = doc.id.uuidString
        var source = topic
        source["source_id"] = attachment.id.uuidString
        source["segment"] = 1
        let checks: [(LibraryTool, Object)] = [
            (.libraries, [:]), (.folders, library), (.topics, ["limit": 1]),
            (.search, ["query": "说明", "limit": 1]), (.topic, topic), (.source, source)
        ]
        for (tool, args) in checks {
            let denied = tool.call(args) { grants }
            #expect(try text(denied, error: true) == ToolFailure.unavailable.rawValue)
        }
        let single = try invoke(.topics, ["library_id": fresh.id.uuidString], grants)
        #expect(single["total"] as? Int == 1)
    }

    @Test("正文生成后撤销并重新授予相同范围，旧回执不得带出正文")
    func replacedRegistryDuringReply() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: home) }
        let registry = MCPAccess.Registry(home: home)
        let book = try LibraryStore.create(at: home.appending(path: "示例库"), name: "示例库")
        let doc = Document(title: "示例", body: "只允许新请求读取的正文")
        let saved = try LibraryStore.save(doc, in: book)
        let issued = try registry.issue(name: "测试客户端")
        let key = try #require(MCPAccess.Key(issued.token))
        func client() throws -> MCPAccess.Client {
            try #require(try registry.catalog().clients.first { $0.id == issued.client.id })
        }
        try registry.allow(saved, for: client())
        let admitted = try registry.authorize(key)
        let query: Object = ["library_id": saved.id.uuidString, "topic_id": doc.id.uuidString]
        var reads = 0
        let denied = LibraryTool.topic.call(query) {
            reads += 1
            if reads == 2 {
                try registry.revoke(id: saved.id, for: client())
                try registry.allow(saved, for: client())
            }
            return try registry.authorize(key).readers()
        }
        #expect(reads == 2)
        #expect(try text(denied, error: true) == ToolFailure.changed.rawValue)
        #expect(throws: Problem.self) { try admitted.validate() }
        let next = try registry.authorize(key)
        let allowed = LibraryTool.topic.call(query, grants: next.readers)
        #expect(try text(allowed, error: false).contains(doc.body))
        // This payload was already produced. Revocation before the first byte
        // must replace the full frame, including any image content.
        let response: Object = ["result": allowed]
        let check = Output.Check(access: next, denied: ["result": ToolPayload.error(.changed)])
        let visible = try Output.frame(response, check: check)
        #expect(String(decoding: visible, as: UTF8.self).contains(doc.body))
        try registry.remove(client())
        let withheld = try Output.frame(response, check: check)
        #expect(!String(decoding: withheld, as: UTF8.self).contains(doc.body))
        let decoded = try #require(try JSONSerialization.jsonObject(with: withheld) as? Object)
        let payload = try #require(decoded["result"] as? Object)
        #expect(try text(payload, error: true) == ToolFailure.changed.rawValue)
    }

    @Test("同库分客户端读取，已知其他客户端的文档标识不能越过授权目录")
    func independentClientRequests() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: home) }
        let registry = MCPAccess.Registry(home: home)
        let left = LibraryFolder(name: "左侧"), right = LibraryFolder(name: "右侧")
        var library = try LibraryStore.create(at: home.appending(path: "资料"), name: "资料")
        for folder in [left, right] { library = try LibraryStore.organize(.create(folder), in: library) }
        let a = Document(title: "甲文", body: "甲方可见内容", folderID: left.id)
        let b = Document(title: "乙文", body: "乙方可见内容", folderID: right.id)
        for doc in [a, b] { library = try LibraryStore.save(doc, in: library) }
        func register(_ folder: LibraryFolder) throws -> MCPAccess.Request {
            let issued = try registry.issue(name: folder.name)
            try registry.allow(library, for: issued.client, folderIDs: [folder.id])
            return try registry.authorize(MCPAccess.Key(issued.token))
        }
        let first = try register(left), second = try register(right)
        for (request, own, other) in [(first, a, b), (second, b, a)] {
            let listing = LibraryTool.topics.call([:], grants: request.readers)
            let summary = try text(listing, error: false)
            #expect(summary.contains(own.title))
            #expect(!summary.contains(other.title))
            let query: Object = ["library_id": library.id.uuidString, "topic_id": other.id.uuidString]
            let denied = LibraryTool.topic.call(query, grants: request.readers)
            #expect(try text(denied, error: true) == ToolFailure.unavailable.rawValue)
        }
    }

    @Test("同一知识库收窄授权必须丢弃旧结果，同名和同内容原件不可跨文档寻址")
    func scopeReplacement() throws {
        let files = FileManager.default
        let work = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: work) }
        let root = work.appending(path: "资料库", directoryHint: .isDirectory)
        let folder = LibraryFolder(name: "使用手册")
        var library = try LibraryStore.create(at: root, name: "资料库")
        library = try LibraryStore.organize(.create(folder), in: library)
        let shared = work.appending(path: "说明.txt"), privateName = work.appending(path: "仅内部.txt")
        let excerpt = "公开片段"
        try Data(excerpt.utf8).write(to: shared)
        try Data(excerpt.utf8).write(to: privateName)
        let manual = Document(title: "说明", body: "参考材料", folderID: folder.id)
        library = try LibraryStore.save(manual, in: library, importing: [shared])
        try Data("内部片段".utf8).write(to: shared)
        let report = Document(title: "日报", body: "内部进度")
        library = try LibraryStore.save(report, in: library, importing: [shared, privateName])
        let visible = try #require(library.documents.first { $0.id == manual.id }?.sources.first)
        let hidden = try #require(library.documents.first { $0.id == report.id }?.sources)
        #expect(hidden.count == 2)
        let full: Object = ["id": library.id.uuidString, "path": root.path]
        var restricted = full
        restricted["folderIDs"] = [folder.id.uuidString]
        let old = try FixtureReader(grant: JSONDecoder().decode(MCPAccess.Grant.self, from: ToolResult.encode(full)))
        let new = try FixtureReader(grant: JSONDecoder().decode(MCPAccess.Grant.self, from: ToolResult.encode(restricted)))
        var reads = 0
        let topic: Object = ["library_id": library.id.uuidString, "topic_id": report.id.uuidString]
        let discarded = LibraryTool.topic.call(topic) {
            reads += 1
            return reads == 1 ? [old] : [new]
        }
        #expect(try text(discarded, error: true) == ToolFailure.changed.rawValue)
        var args = topic
        args["segment"] = 1
        for source in hidden {
            args["source_id"] = source.id.uuidString
            for target in [report, manual] {
                args["topic_id"] = target.id.uuidString
                let rejected = LibraryTool.source.call(args) { [new] }
                #expect(try text(rejected, error: true) == ToolFailure.unavailable.rawValue)
            }
        }
        args["topic_id"] = manual.id.uuidString
        args["source_id"] = visible.id.uuidString
        let allowed = try text(LibraryTool.source.call(args) { [new] }, error: false)
        #expect(allowed.contains(excerpt))
        #expect(!allowed.contains(privateName.lastPathComponent))
    }

    @Test("修订绑定、越界位置和错误来源均不回传内容")
    func staleAndOutOfRange() throws {
        let source = Source(name: "复印件.pdf", digest: "ignored", segments: [])
        let doc = Document(title: "扫描页", body: "", sources: [source])
        let library = book([doc]), grants = [Grant(library)]
        let scope: Object = ["library_id": library.id.uuidString, "revision": library.revision.uuidString]
        let topic = scope.merging(["topic_id": doc.id.uuidString], uniquingKeysWith: { _, b in b })
        var args = topic
        args["source_id"] = source.id.uuidString
        args["segment"] = 1
        let detail = try invoke(.topic, topic, grants)
        #expect(detail["text"] as? String == "")
        #expect(detail["next_offset"] == nil)
        let sources = try #require(detail["sources"] as? [Object])
        #expect(sources.first?["segments"] as? Int == 0)
        let denied = LibraryTool.source.call(args, grants: { grants })
        #expect(try text(denied, error: true) == ToolFailure.range.rawValue)
        for (tool, inputs) in [(LibraryTool.topics, scope), (.folders, scope), (.topic, topic), (.source, args)] {
            var stale = inputs
            stale["revision"] = UUID().uuidString
            let response = tool.call(stale, grants: { grants })
            #expect(try text(response, error: true) == ToolFailure.revision.rawValue)
        }
        for (tool, inputs) in [(LibraryTool.topics, scope), (.folders, scope), (.topic, topic)] {
            var invalid = inputs
            invalid["offset"] = 2
            let response = tool.call(invalid, grants: { grants })
            #expect(try text(response, error: true) == ToolFailure.range.rawValue)
        }
        args["source_id"] = UUID().uuidString
        #expect(try text(LibraryTool.source.call(args, grants: { grants }), error: true) == ToolFailure.unavailable.rawValue)
    }

    @Test("仅列直接子项，目录筛选包含整棵子树并排除根文档")
    func navigation() throws {
        let a = LibraryFolder(name: "甲"), b = LibraryFolder(name: "乙")
        let c = LibraryFolder(name: "丙", parentID: a.id)
        let d = LibraryFolder(name: "丁", parentID: c.id)
        let docs = [nil, a.id, b.id, c.id, d.id].map { Document(title: "回执", body: "会议", folderID: $0) }
        let library = book(docs, folders: [d, a, c, b]), approvals = [Grant(library)]
        var args: Object = ["library_id": library.id.uuidString]
        let root = try items(invoke(.folders, args, approvals))
        #expect(root.compactMap { $0["name"] as? String } == ["甲", "乙"])
        #expect(root.first?["parent_id"] is NSNull)
        #expect(root.first?["folder_count"] as? Int == 1)
        #expect(root.first?["topic_count"] as? Int == 1)
        args["parent_id"] = a.id.uuidString
        let sub = try items(invoke(.folders, args, approvals))
        #expect(sub.compactMap { $0["folder_id"] as? String } == [c.id.uuidString])
        args["parent_id"] = UUID().uuidString
        #expect(try text(LibraryTool.folders.call(args, grants: { approvals }), error: true) == ToolFailure.unavailable.rawValue)
        args["parent_id"] = nil
        args["folder_id"] = a.id.uuidString
        let topics = try items(invoke(.topics, args, approvals))
        #expect(topics.count == 3)
        #expect(topics.last?["folder_path"] as? [String] == ["甲", "丙", "丁"])
        args["query"] = "会议"
        let results = try items(invoke(.search, args, approvals))
        #expect(results.count == topics.count)
        args["folder_id"] = UUID().uuidString
        #expect(try text(LibraryTool.search.call(args, grants: { approvals }), error: true) == ToolFailure.unavailable.rawValue)
    }

    @Test("两千层目录遍历不递归，只返回末段路径与最终目录标识")
    func deepPath() throws {
        var nested: [LibraryFolder] = []
        for i in 0..<2_000 {
            let next = LibraryFolder(name: "层\(i)", parentID: nested.last?.id)
            nested.append(next)
        }
        let first = try #require(nested.first), last = try #require(nested.last)
        let library = book([Document(title: "底层", body: "原文", folderID: last.id)], folders: nested)
        let args: Object = ["library_id": library.id.uuidString, "folder_id": first.id.uuidString]
        let row = try #require(try items(invoke(.topics, args, [Grant(library)])).first)
        #expect(row["folder_path_truncated"] as? Bool == true)
        #expect(row["folder_path"] as? [String] == nested.suffix(ToolLimits.pathComponents).map(\.name))
        #expect(row["folder_id"] as? String == last.id.uuidString)
    }
}

extension ToolTests {
    @Test("授权库列表不受普通页长限制")
    func libraryCount() throws {
        let title = String(repeating: "𠮷", count: Policy.maxName)
        let grants = (0..<MCPAccess.maxLibraries).map { _ in
            Grant(Library(id: UUID(), name: title, revision: UUID(),
                          root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), documents: []))
        }
        let result = try invoke(.libraries, [:], grants)
        #expect(try items(result).count == MCPAccess.maxLibraries)
        #expect(result["next_offset"] == nil)
    }

    @Test("命中字段、原段页码和 Unicode 标量续读一致")
    func citations() throws {
        let padding = String(repeating: "中👩🏻‍💻e\u{301}", count: ToolLimits.beforeMatch)
        let evidence = padding + "证据位置"
        let source = Source(name: "附件外观.pdf", digest: "unused",
                            segments: [Segment(locator: "第 2 页", text: "概述"), Segment(locator: "第 5 页", text: evidence)])
        let doc = Document(title: "题名检索", body: padding + "正文开头", sources: [source], tags: ["标签查找"],
                           attributes: ["栏目": "项目值"])
        let library = book([doc]), approvals = [Grant(library)]
        for (word, field) in [("题名", "title"), ("正文", "body"), ("标签", "tag"), ("栏目", "attribute"),
                              ("项目值", "attribute"), ("附件外观", "filename"), ("证据", "source")] {
            let results = try items(invoke(.search, ["query": word], approvals))
            let hit = try #require(results.first)
            #expect(hit["matched_field"] as? String == field)
            let excerpt = try #require(hit["excerpt"] as? String)
            #expect(excerpt.contains(word))
            if field == "attribute" {
                #expect(hit["attribute_name"] as? String == "栏目")
                #expect(hit["attribute_value"] as? String == "项目值")
            }
            if field == "filename" || field == "source" {
                #expect(hit["source_id"] as? String == source.id.uuidString)
                #expect(hit["source_name"] as? String == source.name)
            }
            guard field == "body" || field == "source" else {
                #expect(hit["offset"] == nil)
                continue
            }
            var args = hit.filter { ["library_id", "topic_id", "source_id", "revision", "offset", "segment"].contains($0.key) }
            if field == "source" {
                #expect(args["segment"] as? Int == 2)
                #expect(hit["locator"] as? String == "第 5 页")
            }
            let tool = field == "source" ? LibraryTool.source : .topic
            let full = try invoke(tool, args, approvals)
            #expect(full["text"] as? String == excerpt)
            #expect(full["locator"] as? String == hit["locator"] as? String)
            args["length"] = 2
            var joined = ""
            while true {
                let page = try invoke(tool, args, approvals)
                let chunk = try #require(page["text"] as? String)
                #expect(chunk.unicodeScalars.count <= 2)
                joined += chunk
                guard let next = page["next_offset"] as? Int else { break }
                let old = try #require(args["offset"] as? Int)
                try #require(next > old)
                args["offset"] = next
            }
            #expect(joined.unicodeScalars.elementsEqual(excerpt.unicodeScalars))
        }
    }

    @Test("完整长标签、深目录和大量来源在预算内连续翻页")
    func wireBudget() throws {
        func label(_ n: Int, _ count: Int) -> String {
            let number = String(n)
            return number + String(repeating: "𠮷", count: count - number.count)
        }
        var folders: [LibraryFolder] = []
        for i in 0..<ToolLimits.pathComponents {
            let folder = LibraryFolder(name: label(i, Policy.maxFolderName), parentID: folders.last?.id)
            folders.append(folder)
        }
        let tags = (0..<Policy.maxTags).map { label($0, Policy.maxTagName) }
        let docs = (0..<ToolLimits.maxPage).map {
            Document(title: label($0, Policy.maxName), body: "命中", folderID: folders.last?.id, tags: tags)
        }
        let grants = [Grant(book(docs, folders: folders))]
        var cursor = 0
        var visited = [String]()
        while true {
            let response = try invoke(.search, ["query": "命中", "limit": ToolLimits.maxPage, "offset": cursor], grants)
            #expect(response["total"] as? Int == docs.count)
            let rows = try items(response)
            #expect(rows.count < ToolLimits.maxPage)
            visited.append(contentsOf: rows.compactMap { $0["topic_id"] as? String })
            guard let next = response["next_offset"] as? Int else { break }
            try #require(next > cursor)
            cursor = next
        }
        #expect(visited == docs.map { $0.id.uuidString })
        var doc = try #require(docs.first)
        doc.body = String(repeating: "𠮷", count: ToolLimits.maxLength)
        doc.sources = (0..<Policy.maxFiles).map { n in
            let ext = ".png"
            return Source(name: label(n, Policy.maxFileName - ext.count) + ext, digest: String(n), segments: [])
        }
        doc.attributes = Dictionary(uniqueKeysWithValues: (0..<Policy.maxAttributes).map {
            (label($0, Policy.maxAttributeName), label($0, Policy.maxAttributeValue))
        })
        let library = book([doc], folders: folders)
        let args: Object = ["library_id": library.id.uuidString, "topic_id": doc.id.uuidString, "length": ToolLimits.maxLength]
        let result = try invoke(.topic, args, [Grant(library)])
        #expect(result["attributes_omitted"] as? Bool == true)
        #expect((result["sources"] as? [Object])?.count == Policy.maxFiles)
        let chunk = try #require(result["text"] as? String)
        #expect(!chunk.isEmpty)
        #expect(result["next_offset"] as? Int == chunk.unicodeScalars.count)
    }

    @Test("取消后的查询不会读取授权或返回材料")
    func cancellation() async {
        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var reads = 0
            let result = LibraryTool.libraries.call([:]) { reads += 1; return [Grant]() }
            return (reads, (try? text(result, error: true)))
        }.value
        #expect(outcome.0 == 0)
        #expect(outcome.1 == ToolFailure.cancelled.rawValue)
    }
}
