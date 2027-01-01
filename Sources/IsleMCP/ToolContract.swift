import Foundation
import IsleCore

enum ToolLimits {
    static let page = 8, maxPage = 20
    static let length = 1_800, maxLength = 4_096
    static let beforeMatch = 35, pathComponents = 8
    static let maxOffset = Policy.maxLibrary
    static let searchDuration: Duration = .seconds(12)
    static let jsonOptions: JSONSerialization.WritingOptions = [.withoutEscapingSlashes, .sortedKeys]
}

enum ToolField: String {
    case library = "library_id", topic = "topic_id", source = "source_id"
    case folder = "folder_id", parent = "parent_id"
    case revision, segment, query, limit, length, offset

    private enum Kind {
        case uuid, query, number(ClosedRange<Int>, fallback: Int?)
    }

    private var kind: Kind {
        switch self {
        case .library, .topic, .source, .folder, .parent, .revision: return .uuid
        case .query: return .query
        case .segment: return .number(1...Policy.maxSegments, fallback: nil)
        case .offset: return .number(0...ToolLimits.maxOffset, fallback: .zero)
        case .limit: return .number(1...ToolLimits.maxPage, fallback: ToolLimits.page)
        case .length: return .number(1...ToolLimits.maxLength, fallback: ToolLimits.length)
        }
    }

    var schema: Object {
        switch kind {
        case .uuid:
            return ["type": "string", "format": "uuid"]
        case .query:
            return ["type": "string", "minLength": 1, "maxLength": Policy.maxQuery]
        case let .number(bounds, fallback):
            var properties: Object = ["type": "integer", "minimum": bounds.lowerBound, "maximum": bounds.upperBound]
            if let fallback { properties["default"] = fallback }
            return properties
        }
    }

    func validate(_ value: Any) throws {
        switch kind {
        case .uuid:
            guard let text = value as? String, let id = UUID(uuidString: text),
                  text.uppercased() == id.uuidString else { throw RPCError.params }
        case .query:
            guard let text = value as? String, !text.clean.isEmpty, text.unicodeScalars.count <= Policy.maxQuery,
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { throw RPCError.params }
        case let .number(bounds, _):
            guard let n = integer(value), bounds.contains(n) else { throw RPCError.params }
        }
    }
}

struct ToolArguments {
    private let values: Object
    let filter: KnowledgeFilter?

    init(_ args: Object, tool: LibraryTool) throws {
        let spec = tool.spec
        let keys = Set(args.keys)
        let permitted = (spec.required + spec.optional).map(\.rawValue) + tool.filters.map(\.rawValue)
        guard keys.isSubset(of: permitted),
              Set(spec.required.map(\.rawValue)).isSubset(of: keys) else { throw RPCError.params }
        for field in spec.required + spec.optional {
            if let value = args[field.rawValue] { try field.validate(value) }
        }
        filter = try KnowledgeFilter(args)
        values = args
        guard tool != .search || !query.isEmpty || filter != nil else { throw RPCError.params }
        guard id(.library) != nil || (id(.folder) == nil && id(.revision) == nil) else {
            throw RPCError.params
        }
    }

    func id(_ field: ToolField) -> UUID? {
        (values[field.rawValue] as? String).flatMap(UUID.init(uuidString:))
    }
    var query: String { (values[ToolField.query.rawValue] as? String)?.clean ?? "" }
    var offset: Int { integer(values[ToolField.offset.rawValue]) ?? .zero }
    var limit: Int { integer(values[ToolField.limit.rawValue]) ?? ToolLimits.page }
    var length: Int { integer(values[ToolField.length.rawValue]) ?? ToolLimits.length }
    var segment: Int? { integer(values[ToolField.segment.rawValue]) }
}

enum ToolFailure: String, Error {
    case credentials = "客户端未授权或凭据已失效。请在纸屿「MCP 访问」中生成专属配置并重新连接。"
    case audit = "无法确认本机访问记录，已停止返回内容。"
    case planParams = "计划参数无效。请核对工具参数、项目标识和快照版本。"
    case planChanged = "未授权或计划快照已变更。请在纸屿中核对计划授权。"
    case noteChanged = "笔记提案授权、资料版本或收件箱不可用。请核对笔记提案授权并重新查询。"
    case noteParams = "笔记提案参数无效，请核对目标、版本、内容和来源。"
    case params = "参数缺失、超出范围或格式无效。folder_id 和 revision 需要同时指定 library_id。请对照 tools/list 重试。"
    case unavailable = "未获授权、知识库不可用或找不到记录。请通过纸屿检查授权并重新查询。"
    case range = "位置超出材料范围，请重新读取文档或目录信息。"
    case changed = "授权已改变，请重新发起查询。"
    case revision = "知识库版本已变化，请重新检索后使用新的 revision。"
    case imageDisabled = "此库未授权图片预览。可在纸屿「MCP 访问 → 授权管理 → 修改范围」开启「允许读取图片预览」。"
    case oversized = "输出过长，请缩小范围后重试。"
    case cancelled = "已取消查询。"
    case timeout = "查询超时。跨库查询可通过 library_id 限定知识库后重试。"
}

enum LibraryTool: String, CaseIterable {
    case libraries = "list_libraries", folders = "list_folders", topics = "list_topics"
    case search = "search_knowledge", topic = "get_topic", source = "get_source"
    case image = "get_image"

    private enum Hint {
        static let page = "offset 从 0 开始，使用 next_offset 翻页。"
        static let scope = "可限定 library_id。folder_id 在授权范围内筛选该目录及下级目录。folder_id 或 revision 需同时指定 library_id。"
        static let read = "offset 和 length 按 Unicode 标量计。"
        static let revision = "传回 revision 可避免混用不同修订。"
        static let filters = "tags 要求全部标签精确匹配，忽略大小写。modified_from 含起点，modified_before 不含终点，按文档修改时间筛选。带筛选时返回 UTC modified_at。"
    }

    fileprivate var filters: [KnowledgeFilter.Field] {
        self == .topics || self == .search ? KnowledgeFilter.Field.allCases : []
    }

    fileprivate var spec: (description: String, required: [ToolField], optional: [ToolField]) {
        switch self {
        case .libraries:
            return ("列出纸屿已授权库、修订及可见文档与目录数量。", [], [])
        case .folders:
            return ("列出直接子目录及其直接下属文档、文件夹数量。省略 parent_id 读取授权范围的顶层。" + Hint.page + Hint.revision,
                    [.library], [.parent, .revision, .offset, .limit])
        case .topics:
            return ("列出授权文档、标签、目录和链接。" + Hint.filters + Hint.scope + Hint.page,
                    [], [.library, .folder, .revision, .offset, .limit])
        case .search:
            return ("query 按单个字面短语检索标题、正文、标签、属性、文件名和已提取原文。结果中的 offset 可传给 get_topic 或 get_source。"
                    + "至少提供 query 或一项标签、时间筛选。省略 query 只返回文档信息。"
                    + Hint.filters + Hint.scope + Hint.page, [], [.query, .library, .folder, .revision, .offset, .limit])
        case .topic:
            return ("读取文档正文和来源目录。sources 中 image_preview 为 true 时，用该项的 source_id 调用 get_image 查看图片，markdown_path 对应正文图片。文字段用 get_source 读取。" + Hint.read + Hint.page + Hint.revision,
                    [.library, .topic], [.revision, .offset, .length])
        case .source:
            return ("按来源和 segment 读取已提取原文及定位符。segment 从 1 开始。图片请用 get_image。" + Hint.read + Hint.page + Hint.revision,
                    [.library, .topic, .source, .segment], [.revision, .offset, .length])
        case .image:
            return ("读取一张已授权的正文配图或图片附件，返回图片预览和尺寸。使用 get_topic 的 sources 中 image_preview 为 true 的 source_id，无需文字段号。动画只读首帧。" + Hint.revision,
                    [.library, .topic, .source], [.revision])
        }
    }

    var definition: Object {
        let fields = spec
        var properties = Dictionary(uniqueKeysWithValues: (fields.required + fields.optional).map { ($0.rawValue, $0.schema) })
        for field in filters { properties[field.rawValue] = field.schema }
        var schema: Object = ["type": "object", "properties": properties,
                              "required": fields.required.map(\.rawValue), "additionalProperties": false]
        if self == .search {
            let conditions = [ToolField.query.rawValue] + filters.map(\.rawValue)
            schema["anyOf"] = conditions.map { ["required": [$0]] }
        }
        return ["name": rawValue, "description": fields.description, "inputSchema": schema,
                "annotations": ["readOnlyHint": true, "destructiveHint": false,
                                "idempotentHint": true, "openWorldHint": false]]
    }
}
