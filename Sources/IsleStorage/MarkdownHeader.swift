import Foundation
import IsleCore

/// Retain raw lines for all YAML we do not own. Never deserialize arbitrary YAML.
struct MarkdownHeader {
    private enum Rule {
        static let bom = "\u{feff}", fence = "---", newline = "\n"
        static let identity = "paperisle-id", tags = "tags", colon = ":", item = "- "
        static let invalid = Problem("Markdown 文档头未闭合，或标识、标签格式不明确。请检查后重试。")
        static let tooLong = Problem("Markdown 文件超过单篇大小限制。")
        static let maximumLines = 8192
    }

    private struct Line {
        var value: String
        let ending: String
        var raw: String { value + ending }
    }

    private var bom = ""
    private var lines = [Line]()
    private var idIndex: Int?
    private var tagLines = IndexSet()
    private(set) var id: UUID?
    private(set) var tags = [String]()
    let body: String

    init(_ text: String) throws {
        guard text.utf8.count <= Policy.maxRecord else { throw Rule.tooLong }
        var input = text[...]
        if input.hasPrefix(Rule.bom) { bom = Rule.bom; input = input.dropFirst() }
        let start = input
        while !input.isEmpty {
            let end = input.firstIndex(where: \.isNewline) ?? input.endIndex
            let line = String(input[..<end])
            let ending = end == input.endIndex ? "" : String(input[end])
            if lines.isEmpty && line != Rule.fence { body = String(start); return }
            guard lines.count < Rule.maximumLines else { throw Rule.tooLong }
            lines.append(Line(value: line, ending: ending))
            input = ending.isEmpty ? input[end...] : input[input.index(after: end)...]
            if lines.count > 1 && line == Rule.fence {
                body = String(input)
                try parse()
                return
            }
        }
        guard lines.isEmpty else { throw Rule.invalid }
        body = ""
    }

    private mutating func parse() throws {
        var i = 1
        let last = lines.count - 1
        while i < last {
            let raw = lines[i].value
            let index = i
            i += 1
            guard raw.first?.isWhitespace != true, !raw.hasPrefix("#"),
                  let colon = raw.firstIndex(of: ":") else { continue }
            let key = String(raw[..<colon]).clean
            let value = String(raw[raw.index(after: colon)...]).clean
            switch key {
            case Rule.identity:
                guard id == nil, let uuid = UUID(uuidString: value), uuid.uuidString == value.uppercased()
                else { throw Rule.invalid }
                id = uuid
                idIndex = index
            case Rule.tags:
                guard tagLines.isEmpty else { throw Rule.invalid }
                tagLines.insert(index)
                var values = [String]()
                if value.isEmpty {
                    while i < last {
                        let item = lines[i].value
                        let trimmed = item.clean
                        if trimmed.isEmpty || trimmed.hasPrefix("#") { i += 1; continue }
                        guard trimmed.hasPrefix(Rule.item) else {
                            if item.first?.isWhitespace == true { throw Rule.invalid }
                            break
                        }
                        values.append(try Self.scalar(String(trimmed.dropFirst(Rule.item.count))))
                        guard values.count <= Policy.maxTags else { throw Rule.invalid }
                        tagLines.insert(i)
                        i += 1
                    }
                } else if let array = try? JSONDecoder().decode([String].self, from: Data(value.utf8)) {
                    values = array
                } else {
                    guard value.hasPrefix("["), value.hasSuffix("]") else { throw Rule.invalid }
                    values = try value.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false)
                        .map { try Self.scalar(String($0)) }
                }
                tags = try Organization.tags(values)
            default:
                let stripped = key.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                guard stripped != Rule.tags, stripped != Rule.identity else { throw Rule.invalid }
            }
        }
    }

    private static func scalar(_ raw: String) throws -> String {
        let value = raw.clean
        if let string = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) { return string }
        if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
            return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        guard !value.isEmpty, value.rangeOfCharacter(from: CharacterSet(charactersIn: "\"'[]{}#&*!|>")) == nil
        else { throw Rule.invalid }
        return value
    }

    func render(id: UUID, tags: [String], body: String) throws -> String {
        guard try Organization.tags(tags) == tags else { throw Rule.invalid }
        let ending = lines.first?.ending ?? Rule.newline
        let identity = Rule.identity + Rule.colon + " " + id.uuidString
        let tagText = Rule.tags + Rule.colon + " " + String(decoding: try JSONEncoder().encode(tags), as: UTF8.self)
        var result = bom + Rule.fence + ending
        if idIndex == nil { result += identity + ending }
        if tagLines.isEmpty && !tags.isEmpty { result += tagText + ending }
        for index in lines.indices.dropFirst().dropLast() {
            let line = lines[index]
            if index == idIndex && id != self.id {
                result += identity + line.ending
            } else if tagLines.contains(index) && tags != self.tags {
                if index == tagLines.first { result += tagText + line.ending }
            } else {
                result += line.raw
            }
        }
        let last = lines.last?.ending ?? ending
        result += Rule.fence + (last.isEmpty && !body.isEmpty ? ending : last) + body
        guard result.utf8.count <= Policy.maxRecord else { throw Rule.tooLong }
        return result
    }
}
