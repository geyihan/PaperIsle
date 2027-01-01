import Foundation
import IsleCore

/// Only operates on documents already visible to the requesting client.
/// The same filters serve list_topics and search_knowledge so pagination
/// and the meaning of a condition-only search stay identical.
struct KnowledgeFilter {
    enum Field: String, CaseIterable {
        case tags
        case from = "modified_from"
        case before = "modified_before"

        var schema: Object {
            switch self {
            case .tags:
                // JSON Schema counts code points. The library uses both a
                // grapheme limit and a byte budget, checked by Organization.
                let element: Object = ["type": "string", "minLength": Rule.minimum, "maxLength": Rule.tagBytes]
                return ["type": "array", "minItems": Rule.minimum, "maxItems": Policy.maxTags,
                        "uniqueItems": true, "items": element, "description": Rule.tagHint]
            case .from, .before:
                return ["type": "string", "format": "date-time", "maxLength": MCPTime.maxBytes,
                        "description": Rule.timeHint]
            }
        }
    }

    private enum Rule {
        static let minimum = 1
        static let tagBytes = Policy.maxTagName * MemoryLayout<Unicode.Scalar>.size
        static let tagHint = "每个标签最多 \(Policy.maxTagName) 个字符、\(tagBytes) 字节。请使用完整标签名，不含井号、逗号、首尾空格或重复项。"
        static let timeHint = "ISO 8601 时间，必须有秒及 Z 或 ±HH:mm 时区，小数秒最多三位。"
    }

    private let tags: Set<String>
    private let from: Date?
    private let before: Date?

    init?(_ args: Object) throws {
        guard Field.allCases.contains(where: { args[$0.rawValue] != nil }) else { return nil }
        func instant(_ field: Field) throws -> Date? {
            guard let raw = args[field.rawValue] else { return nil }
            guard let value = raw as? String, let date = try? MCPTime.parse(value) else { throw RPCError.params }
            return date
        }
        from = try instant(.from)
        before = try instant(.before)
        if let from, let before, from >= before { throw RPCError.params }
        if let raw = args[Field.tags.rawValue] {
            guard let values = raw as? [String], !values.isEmpty, values.count <= Policy.maxTags,
                  values.allSatisfy({ $0.utf8.count <= Rule.tagBytes }),
                  let checked = try? Organization.tags(values), checked == values else { throw RPCError.params }
            tags = Set(checked.map(Organization.key))
        } else {
            tags = []
        }
    }

    func includes(_ document: Document) -> Bool {
        if let from, document.modified < from { return false }
        if let before, document.modified >= before { return false }
        guard !tags.isEmpty else { return true }
        guard tags.count <= document.tags.count else { return false }
        return tags.isSubset(of: document.tags.lazy.map(Organization.key))
    }
}
