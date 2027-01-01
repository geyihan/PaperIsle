import Foundation
import IsleCore
import Testing
@testable import IsleMCP

@Suite("MCP 授权文档的标签和时间筛选")
struct KnowledgeFilterTests {
    private typealias Key = ToolResult
    private enum Field {
        static let from = "modified_from", before = "modified_before", date = "modified_at"
        static let query = "query", tags = "tags", limit = "limit", error = "isError", content = "content"
        static let schema = "inputSchema", properties = "properties", any = "anyOf", required = "required"
        static let criteria: Set<String> = [from, before, tags]
    }
    private enum Sample {
        static let first = "2028-02-29T00:00:00+08:00", last = "2028-03-01T00:00:00+08:00"
        static let firstUTC = "2028-02-28T16:00:00.000Z", lastInside = "2028-02-29T15:59:59.999Z"
        static let fraction: TimeInterval = 0.0002
        static let name = "检索样本", folder = "研究", child = "录音", title = "访谈记录"
        static let term = "样本摘要", privateText = "不应出现在纯筛选结果"
        static let stored = ["Café", "归档"], requested = ["归档", "CAFE\u{301}"]
        static let partial = ["Café", "归档前校对"], duplicate = ["Café", "CAFE\u{301}"]
        static let extended = String(repeating: "a\u{301}", count: Policy.maxTagName)
        static let one = 1, pair = 2
        static var inputs: Object { [Field.tags: requested, Field.from: first, Field.before: last] }
    }

    private struct Reader: AuthorizedLibraryReader {
        let book: Library
        let stale: Bool
        let imagePreviews = false
        var id: UUID { book.id }
        init(_ documents: [Document], folders: [LibraryFolder] = [], stale: Bool = false) {
            book = Library(id: UUID(), name: Sample.name, revision: UUID(), root: FileManager.default.temporaryDirectory,
                           documents: documents, folders: folders)
            self.stale = stale
        }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func load() throws -> Library { book }
        func verifyRevision(_ revision: UUID) throws {
            guard !stale, revision == book.revision else { throw ToolFailure.unavailable }
        }
        func loadImage(document: UUID, source: UUID, revision: UUID?) throws -> AuthorizedImage? {
            Issue.record("筛选不应读取图片")
            throw ToolFailure.unavailable
        }
    }

    private func payload(_ tool: LibraryTool, _ args: Object, _ readers: [Reader]) throws -> Object {
        let response = tool.call(args) { readers }
        try #require(response[Field.error] as? Bool == false)
        let json = try #require((response[Field.content] as? [Object])?.first?[Key.text] as? String)
        #expect(!json.contains(FileManager.default.temporaryDirectory.path))
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object)
    }

    @Test("仅列表和检索工具接受筛选，检索声明至少一项条件")
    func discovery() throws {
        for tool in LibraryTool.allCases {
            let schema = try #require(tool.definition[Field.schema] as? Object)
            let properties = try #require(schema[Field.properties] as? Object)
            let found = Set(properties.keys).intersection(Field.criteria)
            if tool == .search || tool == .topics {
                #expect(found == Field.criteria)
            } else {
                #expect(found.isEmpty)
            }
            if tool == .search {
                let clauses = try #require(schema[Field.any] as? [[String: [String]]])
                #expect(Set(clauses.flatMap { $0[Field.required] ?? [] }) == Field.criteria.union([Field.query]))
            } else {
                #expect(schema[Field.any] == nil)
            }
        }
    }

    @Test("输入非法、空条件和颠倒区间在获取授权前拦截")
    func invalid() {
        let bad: [Object] = [
            [:], [Key.library: UUID().uuidString], [Field.query: "", Field.tags: Sample.requested],
            [Field.tags: NSNull()], [Field.tags: "归档"], [Field.tags: [] as [String]], [Field.tags: [true]],
            [Field.tags: [""]], [Field.tags: ["  "]], [Field.tags: ["错\n行"]], [Field.tags: [" 空格"]],
            [Field.tags: ["#归档"]], [Field.tags: ["甲，乙"]], [Field.tags: Sample.duplicate],
            [Field.tags: [String(repeating: "a", count: Policy.maxTagName + Sample.one)]],
            [Field.tags: (Int.zero...Policy.maxTags).map(String.init)],
            [Field.from: NSNull()], [Field.before: true], [Field.before: "2028-02-29T00:00:00"],
            [Field.from: "2028-02-30T00:00:00Z"], [Field.from: Sample.first, Field.before: Sample.firstUTC],
            [Field.from: Sample.last, Field.before: Sample.first], [Field.from: Sample.first, Key.folder: UUID().uuidString]
        ]
        var reads = Int.zero
        for args in bad {
            let reply = LibraryTool.search.call(args) { reads += Sample.one; return [Reader]() }
            #expect(reply[Field.error] as? Bool == true)
        }
        #expect(reads == .zero)
    }

    @Test("按全部精确标签与修改时间交集筛选后再跨库分页，含起点不含终点")
    func pagination() throws {
        let first = try MCPTime.parse(Sample.first), last = try MCPTime.parse(Sample.last)
        func doc(_ date: Date, tags: [String] = Sample.stored) -> Document {
            Document(title: Sample.title, body: Sample.privateText, modified: date, tags: tags)
        }
        let a = doc(first), b = doc(last.addingTimeInterval(-Sample.fraction))
        let readers = [Reader([doc(first.addingTimeInterval(-Sample.fraction)), doc(first, tags: Sample.partial), a]),
                       Reader([doc(first, tags: []), b, doc(last)])]
        for tool in [LibraryTool.search, .topics] {
            var filter = Sample.inputs
            filter[Field.limit] = Sample.one
            let page = try payload(tool, filter, readers)
            #expect(page[Key.total] as? Int == Sample.pair)
            let row = try #require((page[Key.items] as? [Object])?.first)
            #expect(row[Key.topic] as? String == a.id.uuidString)
            #expect(row[Field.date] as? String == Sample.firstUTC)
            #expect(row[Key.field] == nil && row[Key.excerpt] == nil && row[Key.offset] == nil && row[Key.text] == nil)
            let next = try #require(page[Key.next] as? Int)
            #expect(next == Sample.one)
            filter[Key.offset] = next
            let second = try payload(tool, filter, readers)
            let other = try #require((second[Key.items] as? [Object])?.first)
            #expect(other[Key.topic] as? String == b.id.uuidString)
            #expect(other[Field.date] as? String == Sample.lastInside)
            #expect(second[Key.next] == nil)
            let resumed = try payload(tool, [Field.from: Sample.lastInside, Field.before: Sample.last], readers)
            #expect(resumed[Key.total] as? Int == Sample.one)
        }
    }

    @Test("可组合关键词、目录、版本与标签，保留命中字段和旧回包")
    func scopeAndCitation() throws {
        let folder = LibraryFolder(name: Sample.folder)
        let child = LibraryFolder(name: Sample.child, parentID: folder.id)
        let visible = Document(title: Sample.title, body: Sample.term, folderID: child.id, tags: [Sample.extended])
        let root = Document(title: Sample.title, body: Sample.term, tags: [Sample.extended])
        let noText = Document(title: Sample.title, body: Sample.privateText, folderID: child.id, tags: [Sample.extended])
        let grant = Reader([root, noText, visible], folders: [child, folder])
        var args: Object = [Field.query: Sample.term, Key.library: grant.id.uuidString, Key.folder: folder.id.uuidString,
                            Key.revision: grant.book.revision.uuidString]
        let legacy = try payload(.search, args, [grant])
        let old = try #require((legacy[Key.items] as? [Object])?.first)
        #expect(old[Field.date] == nil)
        args[Field.tags] = [Sample.extended]
        let result = try payload(.search, args, [grant])
        #expect(result[Key.total] as? Int == Sample.one)
        let row = try #require((result[Key.items] as? [Object])?.first)
        #expect(row[Key.topic] as? String == visible.id.uuidString)
        #expect(row[Key.field] as? String == ToolMatch.body.rawValue)
        #expect(row[Key.excerpt] as? String == Sample.term)
        #expect(row[Key.offset] as? Int == Int.zero)
        #expect(row[Field.date] as? String != nil)
        args[Key.revision] = UUID().uuidString
        let denied = LibraryTool.search.call(args) { [grant] }
        #expect(denied[Field.error] as? Bool == true)
    }

    @Test("即使授权库无命中或结果已满页，撤权和修订变化仍阻止交付")
    func recheck() throws {
        let found = Reader([Document(title: Sample.privateText, body: Sample.term, tags: Sample.stored)])
        let empty = Reader([], stale: true)
        let filter: Object = [Field.tags: Sample.requested, Field.limit: Sample.one]
        let stale = LibraryTool.search.call(filter) { [found, empty] }
        var reads = Int.zero
        let revoked = LibraryTool.topics.call(filter) {
            reads += Sample.one
            return reads == Sample.one ? [found] : []
        }
        #expect(reads == Sample.pair)
        for reply in [stale, revoked] {
            #expect(reply[Field.error] as? Bool == true)
            let text = try #require((reply[Field.content] as? [Object])?.first?[Key.text] as? String)
            #expect(!text.contains(Sample.privateText))
        }
    }
}
