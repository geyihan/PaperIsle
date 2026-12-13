import Foundation
import IsleCore

/// A query is parsed once. Only positive, unqualified text is safe for FTS
/// preselection because folder names, dates and file types are not indexed text.
struct AdvancedQuery: Sendable {
    enum Field: String, Sendable {
        case tag, folder, type, author, library, after, before
    }

    enum Requirement: Sendable {
        case tag(String), author(String), library(String), kind(LibraryKind), suffix(String)
        case after(Date), before(Date)
    }

    struct FolderPath: Sendable {
        let anchored: Bool
        let parts: [String]
        let excluded: Bool
    }

    private(set) var terms = [String]()
    private(set) var exclusions = [String]()
    private(set) var paths = [FolderPath]()
    private(set) var requirements = [(test: Requirement, excluded: Bool)]()

    var isEmpty: Bool { terms.isEmpty && exclusions.isEmpty && paths.isEmpty && requirements.isEmpty }
    var indexTerm: String? { terms.max { $0.count < $1.count } }

    private enum Syntax {
        static let colon: Character = ":"
        static let slash: Character = "/"
        static let minus: Character = "-"
        static let quote: Character = "\""
        static let escape: Character = "\\"
        static let delimited: [Character: Character] = [quote: quote, "“": "”"]
        static let kinds: [String: LibraryKind] = [
            "note": .note, "topic": .topic, "pdf": .pdf, "image": .image,
            "docx": .word, "word": .word, "xlsx": .workbook, "excel": .workbook,
            "pptx": .slides, "powerpoint": .slides, "untagged": .untagged, "root": .root
        ]
        static let dateWidths = [4, 2, 2]
        static let dateError = Problem("日期须为有效的 YYYY-MM-DD，例如 2026-12-01。")
        static let missing = Problem("搜索条件不完整，请填写字段值或排除词。")
        static let unbalanced = Problem("短语需要成对的双引号，各搜索条件之间用空格分隔。")
    }

    static func quoted(_ value: String) -> String {
        var result = String(Syntax.quote)
        for char in value {
            if char == Syntax.escape || char == Syntax.quote { result.append(Syntax.escape) }
            result.append(char)
        }
        result.append(Syntax.quote)
        return result
    }

    init(_ raw: String) throws {
        guard raw.utf8.count <= ReadingPolicy.maxQueryBytes, raw.count <= Policy.maxQuery,
              raw.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("搜索条件不能含控制字符或超过 \(Policy.maxQuery) 个字符。")
        }
        var lexer = Lexer(rest: raw[...])
        var earliest: Date?, latest: Date?
        while let token = try lexer.next() {
            let value = token.text
            guard let field = token.field else {
                if token.excluded { exclusions.append(value) }
                else { terms.append(value) }
                continue
            }
            let requirement: Requirement
            switch field {
            case .folder:
                let anchored = value.first == Syntax.slash
                let rawPath = anchored ? value.dropFirst() : value[...]
                let components = rawPath.split(separator: Syntax.slash, omittingEmptySubsequences: false)
                let parts = try components.map { Organization.key(try Organization.folderName(String($0))) }
                guard !parts.isEmpty else { throw Syntax.missing }
                paths.append(FolderPath(anchored: anchored, parts: parts, excluded: token.excluded))
                continue
            case .tag:
                _ = try Organization.tags([value])
                requirement = .tag(Organization.key(value))
            case .author:
                requirement = .author(Organization.key(value))
            case .library:
                requirement = .library(Organization.key(value))
            case .type:
                let suffix = value.lowercased()
                if let kind = Syntax.kinds[suffix] {
                    requirement = .kind(kind)
                } else if Policy.extensions.contains(suffix) {
                    requirement = .suffix(suffix)
                } else {
                    throw Problem("无法识别资料类型。可使用 note、topic、image 或支持的文件扩展名。")
                }
            case .after, .before:
                let date = try Self.startOfDay(value)
                if (field == .after) != token.excluded {
                    earliest = max(earliest ?? date, date)
                } else {
                    latest = min(latest ?? date, date)
                }
                continue
            }
            requirements.append((requirement, token.excluded))
        }
        if let earliest, let latest, earliest >= latest {
            throw Problem("起始日期需早于截止日期，截止当天不包含在范围内。")
        }
        if let earliest { requirements.append((.after(earliest), false)) }
        if let latest { requirements.append((.before(latest), false)) }
    }

    /// UTC conversion is intentionally avoided. A calendar day may be shorter or
    /// longer than 24 hours in the current time zone.
    private static func startOfDay(_ input: String) throws -> Date {
        let parts = input.split(separator: Syntax.minus, omittingEmptySubsequences: false)
        guard parts.map(\.utf8.count) == Syntax.dateWidths,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let year = Int(parts[0]), year > 0, let month = Int(parts[1]), let day = Int(parts[2])
        else { throw Syntax.dateError }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let components = DateComponents(year: year, month: month, day: day)
        guard components.isValidDate(in: calendar), let date = calendar.date(from: components) else { throw Syntax.dateError }
        return calendar.startOfDay(for: date)
    }

    private struct Token {
        let field: Field?
        let text: String
        let excluded: Bool
    }

    private struct Lexer {
        var rest: Substring

        mutating func next() throws -> Token? {
            rest = rest.drop(while: \.isWhitespace)
            guard !rest.isEmpty else { return nil }
            let excluded = rest.first == Syntax.minus
            if excluded { rest.removeFirst() }
            // Only reserved field names act as operators. URLs and strings such
            // as "sync:failed" stay literal, even when they contain more colons.
            let prefix = rest.prefix(while: { $0.isASCII && $0.isLetter })
            var field: Field?
            if let key = Field(rawValue: prefix.lowercased()), rest[prefix.endIndex...].first == Syntax.colon {
                field = key
                rest = rest[prefix.endIndex...].dropFirst()
            }
            let value: String
            if let first = rest.first, let closing = Syntax.delimited[first] {
                rest.removeFirst()
                var content = ""
                while let char = rest.first, char != closing {
                    rest.removeFirst()
                    if char == Syntax.escape, let escaped = rest.first, escaped == closing || escaped == Syntax.escape {
                        content.append(rest.removeFirst())
                    } else {
                        content.append(char)
                    }
                }
                guard rest.popFirst() == closing, rest.first?.isWhitespace ?? true else { throw Syntax.unbalanced }
                value = content.clean
            } else {
                let word = rest.prefix { !$0.isWhitespace }
                value = String(word)
                rest = rest[word.endIndex...]
            }
            guard !value.isEmpty else { throw Syntax.missing }
            return Token(field: field, text: value, excluded: excluded)
        }
    }
}
