import Foundation
import IsleCore
import OSLog

private enum Limits {
    static let page = 8, maxPage = 20
    static let length = 1800, maxLength = 4096
    static let beforeMatch = 35
    static let maxOffset = Policy.maxLibrary
    static let searchDuration: Duration = .seconds(12)
}

private enum Field: String {
    case library = "library_id", topic = "topic_id", source = "source_id"
    case segment, query, limit, length, offset

    var schema: Object {
        switch self {
        case .library, .topic, .source:
            return ["type": "string", "format": "uuid"]
        case .query:
            return ["type": "string", "minLength": 1, "maxLength": Policy.maxQuery]
        case .offset:
            return ["type": "integer", "minimum": 0, "maximum": Limits.maxOffset, "default": 0]
        case .segment:
            return ["type": "integer", "minimum": 1, "maximum": Policy.maxSegments]
        case .length:
            return ["type": "integer", "minimum": 1, "maximum": Limits.maxLength, "default": Limits.length]
        case .limit:
            return ["type": "integer", "minimum": 1, "maximum": Limits.maxPage, "default": Limits.page]
        }
    }
}

private struct Arguments {
    let values: Object

    init(_ args: Object, required: [Field], optional: [Field]) throws {
        let keys = Set(args.keys)
        guard keys.isSubset(of: (required + optional).map(\.rawValue)),
              Set(required.map(\.rawValue)).isSubset(of: keys) else { throw RPCError.params }
        for field in required + optional {
            guard let value = args[field.rawValue] else { continue }
            switch field {
            case .library, .topic, .source:
                guard let id = value as? String, let parsed = UUID(uuidString: id),
                      id.uppercased() == parsed.uuidString else { throw RPCError.params }
            case .query:
                guard let query = value as? String, !query.clean.isEmpty, query.unicodeScalars.count <= Policy.maxQuery,
                      query.rangeOfCharacter(from: .controlCharacters) == nil else { throw RPCError.params }
            default:
                guard let n = integer(value), let lower = field.schema["minimum"] as? Int,
                      let upper = field.schema["maximum"] as? Int, (lower...upper).contains(n) else {
                    throw RPCError.params
                }
            }
        }
        values = args
    }

    func id(_ key: Field) -> UUID? { (values[key.rawValue] as? String).flatMap(UUID.init(uuidString:)) }
    var query: String { (values[Field.query.rawValue] as? String)?.clean ?? "" }
    var offset: Int { integer(values[Field.offset.rawValue]) ?? 0 }
    var limit: Int { integer(values[Field.limit.rawValue]) ?? Limits.page }
    var length: Int { integer(values[Field.length.rawValue]) ?? Limits.length }
}

private enum ToolFailure: String, Error {
    case unavailable = "未获授权、知识库不可用或找不到记录。请通过纸屿检查授权并重新查询。"
    case range = "位置已超出材料范围，请重新读取文档信息。"
    case changed = "授权已改变，请重新发起查询。"
    case oversized = "输出过长，请缩小范围后重试。"
    case timeout = "跨库查询超过时限，请通过 library_id 限定知识库后重试。"
}

enum LibraryTool: String, CaseIterable {
    case libraries = "list_libraries", topics = "list_topics", search = "search_knowledge"
    case topic = "get_topic", source = "get_source"

    private var spec: (description: String, required: [Field], optional: [Field]) {
        switch self {
        case .libraries:
            return ("列出纸屿中允许此 MCP 读取的库及文档数量。", [], [])
        case .topics:
            return ("列出授权文档，可限定库。offset 从 0 开始，按 next_offset 翻页。", [], [.library, .offset, .limit])
        case .search:
            return ("检索授权库的题名、正文、来源名与原文。结果中的 offset 可传入 get_topic 或 get_source。", [.query], [.library, .offset, .limit])
        case .topic:
            return ("按库与专题 ID 分段读取正文与引用目录。offset 和 length 按 Unicode 标量计，起点为 0。", [.library, .topic], [.offset, .length])
        case .source:
            return ("按库、专题和来源 ID 读取原文。segment 从 1 开始，offset 和 length 按 Unicode 标量计，起点为 0。",
                    [.library, .topic, .source, .segment], [.offset, .length])
        }
    }

    var definition: Object {
        let fields = spec
        let properties = Dictionary(uniqueKeysWithValues: (fields.required + fields.optional).map { ($0.rawValue, $0.schema) })
        let schema: Object = ["type": "object", "properties": properties,
                              "required": fields.required.map(\.rawValue), "additionalProperties": false]
        return ["name": rawValue, "description": fields.description, "inputSchema": schema,
                "annotations": ["readOnlyHint": true, "destructiveHint": false,
                                "idempotentHint": true, "openWorldHint": false]]
    }

    func call(_ values: Object) throws -> Object {
        let trace = UUID().uuidString
        let log = ProtocolConfig.logger
        log.info("MCP start \(self.rawValue, privacy: .public) \(trace, privacy: .public)")
        do {
            let args = try Arguments(values, required: spec.required, optional: spec.optional)
            let grants = try MCPAccess.grants()
            let payload = try execute(args, grants: grants)
            let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes, .sortedKeys])
            guard bytes.count <= Policy.maxReply else { throw ToolFailure.oversized }
            // Do not return a stale response if the user revoked access during a long search.
            guard try grants == MCPAccess.grants() else { throw ToolFailure.changed }
            log.info("MCP complete \(trace, privacy: .public)")
            let content = ["type": "text", "text": String(decoding: bytes, as: UTF8.self)]
            return ["content": [content], "isError": false]
        } catch RPCError.params {
            log.error("MCP invalid tool arguments \(trace, privacy: .public)")
            return ["content": [["type": "text", "text": "参数缺失、超出范围或格式无效，请对照 tools/list 重试。"]], "isError": true]
        } catch {
            let problem = (error as? ToolFailure) ?? .unavailable
            log.error("MCP failed \(trace, privacy: .public) \(problem.rawValue, privacy: .public)")
            return ["content": [["type": "text", "text": problem.rawValue]], "isError": true]
        }
    }

    private func execute(_ args: Arguments, grants: [MCPAccess.Grant]) throws -> Object {
        let libraryID = args.id(.library)
        let selected = grants.filter { libraryID == nil || $0.id == libraryID }
        if libraryID != nil && selected.isEmpty { throw ToolFailure.unavailable }
        if self == .topic || self == .source {
            guard let library = try selected.first?.load(),
                  let doc = library.documents.first(where: { $0.id == args.id(.topic) }) else {
                throw ToolFailure.unavailable
            }
            return try detail(doc, in: library, args: args)
        }

        var hits: [Object] = []
        var total = 0, skipped = 0
        let deadline = ContinuousClock.now + Limits.searchDuration
        // Release each book before loading the next. Never build a single in-memory aggregate index.
        for grant in selected {
            guard ContinuousClock.now < deadline else { throw ToolFailure.timeout }
            try autoreleasepool {
                guard let library = try? grant.load() else {
                    if libraryID != nil { throw ToolFailure.unavailable }
                    skipped += 1
                    return
                }
                if self == .libraries {
                    hits.append(["library_id": library.id.uuidString, "name": library.name, "count": library.documents.count])
                    total += 1
                    return
                }
                for doc in library.documents {
                    guard ContinuousClock.now < deadline else { throw ToolFailure.timeout }
                    guard doc.matches(args.query) else { continue }
                    if total >= args.offset, hits.count < args.limit {
                        var hit: Object = ["library_id": library.id.uuidString, "topic_id": doc.id.uuidString,
                                           "title": doc.title, "source_count": doc.sources.count]
                        if self == .search { addMatch(to: &hit, doc: doc, query: args.query) }
                        hits.append(hit)
                    }
                    total += 1
                }
            }
        }
        var page: Object = ["items": hits, "total": total, "unavailable_libraries": skipped]
        let next = args.offset + hits.count
        if next < total { page["next_offset"] = next }
        return page
    }

    private func addMatch(to result: inout Object, doc: Document, query: String) {
        func match(_ string: String) -> Bool {
            guard let range = string.range(of: query, options: .caseInsensitive, locale: .current) else { return false }
            let index = string.unicodeScalars.distance(from: string.startIndex, to: range.lowerBound)
            let offset = max(0, index - Limits.beforeMatch)
            result["offset"] = offset
            result["excerpt"] = String(string.unicodeScalars.dropFirst(offset).prefix(Policy.excerptLength))
            return true
        }
        if match(doc.body) { return }
        for source in doc.sources {
            for (i, segment) in source.segments.enumerated() where match(segment.text) {
                result["source_id"] = source.id.uuidString
                result["segment"] = i + 1
                result["locator"] = segment.locator
                return
            }
        }
        result["excerpt"] = String(doc.body.unicodeScalars.prefix(Policy.excerptLength))
    }

    private func detail(_ doc: Document, in library: Library, args: Arguments) throws -> Object {
        var data: Object = ["library_id": library.id.uuidString, "topic_id": doc.id.uuidString,
                            "title": doc.title, "revision": library.revision.uuidString]
        let text: String
        if self == .topic {
            text = doc.body
            data["sources"] = doc.sources.map { source -> Object in
                ["source_id": source.id.uuidString, "name": source.name, "segments": source.segments.count]
            }
        } else {
            guard let source = doc.sources.first(where: { $0.id == args.id(.source) }),
                  let segment = integer(args.values[Field.segment.rawValue]),
                  segment <= source.segments.count else { throw ToolFailure.range }
            let part = source.segments[segment - 1]
            data["source_id"] = source.id.uuidString
            data["name"] = source.name
            data["segment"] = segment
            data["locator"] = part.locator
            data["segments"] = source.segments.count
            text = part.text
        }
        let scalars = text.unicodeScalars
        guard args.offset <= scalars.count else { throw ToolFailure.range }
        let chunk = scalars.dropFirst(args.offset).prefix(args.length)
        data["text"] = String(chunk)
        data["offset"] = args.offset
        let next = args.offset + chunk.count
        if next < scalars.count { data["next_offset"] = next }
        return data
    }
}
