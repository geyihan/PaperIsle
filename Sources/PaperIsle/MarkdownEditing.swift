import Foundation
import IsleCore

/// Only the selected plain text crosses into the writing sheet. AppKit ranges
/// must also be whole Swift characters, including joined emoji and CRLF.
struct WritingTextSelection: Identifiable {
    let id = UUID()
    let revision: UUID
    let range: NSRange
    let text: String

    init?(in body: String, range: NSRange, revision: UUID) {
        guard range.length > .zero, (try? MarkdownPolicy.check(range, in: body)) != nil,
              let indices = Range(range, in: body) else { return nil }
        self.revision = revision
        self.range = range
        text = String(body[indices])
    }

    func matches(_ body: String, range: NSRange, revision: UUID) -> Bool {
        guard revision == self.revision, range == self.range,
              let indices = Range(range, in: body) else { return false }
        return text.utf8.elementsEqual(body[indices].utf8)
    }
}

enum MarkdownPolicy {
    static let invalid = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)
    static let fieldBytes = Policy.maxQuery * MemoryLayout<Unicode.Scalar>.size
    static let stale = Problem("选区已变化，请重新选择正文。")
    static let missing = Problem("正文中没有匹配项。")
    static let limit = Problem("正文含非法控制字符，或超过 \(Policy.maxNote) 个字符或 \(Policy.maxRecord / Policy.mebibyte) MiB。")
    static let queryLimit = Problem("查找和替换各限单行 \(Policy.maxQuery) 字，请检查输入。")
    static let composition = Problem("请先完成当前输入，再执行此操作。")
    static let singleLine = Problem("行内格式仅用于单行，请重新选择。")
    static let backtick = Problem("所选文字内有反引号，无法直接添加行内代码。")

    static func validate(_ text: String) throws {
        guard text.utf8.count <= Policy.maxRecord, text.count <= Policy.maxNote,
              text.rangeOfCharacter(from: invalid) == nil else { throw limit }
    }

    static func field(_ value: String) throws {
        guard value.utf8.count <= fieldBytes, value.count <= Policy.maxQuery,
              value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw queryLimit
        }
    }

    static func check(_ range: NSRange, in text: String) throws {
        let body = text as NSString
        let length = body.length
        func boundary(_ offset: Int) -> Bool {
            // NSString treats CR and LF as separate boundaries. Swift and the
            // editor treat the pair as a single character.
            offset == length || (body.rangeOfComposedCharacterSequence(at: offset).location == offset &&
                String.Index(utf16Offset: offset, in: text).samePosition(in: text) != nil)
        }
        guard range.location >= 0, range.location <= length, range.length >= 0,
              range.length <= length - range.location,
              boundary(range.location), boundary(NSMaxRange(range))
        else { throw stale }
    }
}

/// AppKit selections are UTF-16 offsets. A toolbar command or a batch replacement
/// becomes one contiguous, undoable edit and an explicit post-edit selection.
struct MarkdownEdit {
    let range: NSRange
    let replacement: String
    let selection: NSRange

    func applying(to text: String) throws -> String {
        try MarkdownPolicy.check(range, in: text)
        guard replacement.utf8.count <= Policy.maxRecord else { throw MarkdownPolicy.limit }
        let result = (text as NSString).replacingCharacters(in: range, with: replacement)
        try MarkdownPolicy.validate(result)
        try MarkdownPolicy.check(selection, in: result)
        return result
    }
}

enum MarkdownFormat: String, CaseIterable {
    case title = "# ", section = "## ", subsection = "### "
    case bold = "**", italic = "_", strike = "~~", code = "\u{60}"
    case quote = "> ", list = "- ", task = "- [ ] "
    case highlight = "==", formula = "$"

    func edit(in text: String, selection: NSRange) throws -> MarkdownEdit {
        try MarkdownPolicy.validate(text)
        try MarkdownPolicy.check(selection, in: text)
        let result: MarkdownEdit
        switch self {
        case .bold, .italic, .strike, .code, .highlight, .formula: result = try inline(text, selection)
        case .task: result = try taskEdit(text, selection)
        case .title, .section, .subsection, .quote, .list: result = try block(text, selection)
        }
        _ = try result.applying(to: text)
        return result
    }

    private func inline(_ text: String, _ selected: NSRange) throws -> MarkdownEdit {
        let body = text as NSString, value = body.substring(with: selected)
        guard value.rangeOfCharacter(from: .newlines) == nil else { throw MarkdownPolicy.singleLine }
        let marker = rawValue, width = marker.utf16.count
        let end = NSMaxRange(selected)
        let pair = width + width
        if selected.length >= pair, value.hasPrefix(marker), value.hasSuffix(marker) {
            let inner = String(value.dropFirst(marker.count).dropLast(marker.count))
            return MarkdownEdit(range: selected, replacement: inner,
                                selection: NSRange(location: selected.location, length: inner.utf16.count))
        }
        if selected.location >= width, end + width <= body.length,
           body.substring(with: NSRange(location: selected.location - width, length: width)) == marker,
           body.substring(with: NSRange(location: end, length: width)) == marker {
            let outer = NSRange(location: selected.location - width, length: selected.length + pair)
            return MarkdownEdit(range: outer, replacement: value, selection: NSRange(location: outer.location, length: selected.length))
        }
        guard self != .code || !value.contains(marker) else { throw MarkdownPolicy.backtick }
        return MarkdownEdit(range: selected, replacement: marker + value + marker,
                            selection: NSRange(location: selected.location + width, length: selected.length))
    }

    private struct Line {
        let text: String
        let ending: String
        let start: Int
        let prefix: String
        let ignored: Bool
    }

    private static func prefix(_ text: String) -> String {
        for item in [Self.list, Self.quote] where text.hasPrefix(item.rawValue) { return item.rawValue }
        let signs = text.prefix { $0 == ReadingPolicy.headingPrefix }
        guard !signs.isEmpty, signs.count <= ReadingPolicy.maxHeadingDepth,
              text[signs.endIndex...].first == " " else { return "" }
        return String(signs) + " "
    }

    // A selection can start halfway through a table. Use the complete document
    // once per command, including the delimiter line, and leave typing alone.
    static func tableLineStarts(in text: String) throws -> Set<Int> {
        Set(try MarkdownTable.parse(text).flatMap { $0.lineRanges.map(\.location) })
    }

    private func block(_ text: String, _ selected: NSRange) throws -> MarkdownEdit {
        let tableLines = try Self.tableLineStarts(in: text)
        let body = text as NSString
        let coverage = body.lineRange(for: selected)
        var start = coverage.location
        var rows = [Line]()
        repeat {
            var end = start, content = start
            body.getLineStart(nil, end: &end, contentsEnd: &content, for: NSRange(location: start, length: 0))
            let row = body.substring(with: NSRange(location: start, length: content - start))
            let ending = body.substring(with: NSRange(location: content, length: end - content))
            rows.append(Line(text: row, ending: ending, start: start, prefix: Self.prefix(row),
                             ignored: tableLines.contains(start) || (selected.length > 0 && row.clean.isEmpty)))
            start = end
        } while start < NSMaxRange(coverage)

        let remove = rows.allSatisfy { $0.ignored || $0.prefix == rawValue }
        var output = ""
        var lower = selected.location, upper = NSMaxRange(selected)
        for row in rows {
            if row.ignored { output += row.text + row.ending; continue }
            let next = remove ? "" : rawValue
            output += next + row.text.dropFirst(row.prefix.count) + row.ending
            func delta(_ offset: Int) -> Int {
                guard offset >= row.start else { return 0 }
                return next.utf16.count - min(row.prefix.utf16.count, offset - row.start)
            }
            lower += delta(selected.location)
            upper += delta(NSMaxRange(selected))
        }
        return MarkdownEdit(range: coverage, replacement: output, selection: NSRange(location: lower, length: upper - lower))
    }
}

struct MarkdownLookup {
    private let source: String
    let hits: [NSRange]

    init(in text: String, query: String, matchCase: Bool) throws {
        try MarkdownPolicy.validate(text)
        try MarkdownPolicy.field(query)
        guard !query.isEmpty else { throw MarkdownPolicy.missing }
        source = text
        let body = text as NSString
        let options: NSString.CompareOptions = matchCase ? [] : [.caseInsensitive]
        var results = [NSRange]()
        var offset = 0
        while offset < body.length {
            let match = body.range(of: query, options: options, range: NSRange(location: offset, length: body.length - offset))
            guard match.location != NSNotFound, match.length > 0 else { break }
            let whole = body.rangeOfComposedCharacterSequences(for: match)
            // Never replace half a grapheme, e.g. a base emoji without its skin tone.
            if whole == match { results.append(match) }
            offset = NSMaxRange(whole)
        }
        hits = results
    }

    func first(atOrAfter offset: Int) -> Int {
        hits.firstIndex { $0.location >= offset } ?? hits.startIndex
    }

    func replace(in text: String, at index: Int?, with value: String) throws -> MarkdownEdit {
        guard text.utf8.elementsEqual(source.utf8) else { throw MarkdownPolicy.stale }
        try MarkdownPolicy.field(value)
        guard let first = hits.first, let last = hits.last else { throw MarkdownPolicy.missing }
        let change: MarkdownEdit
        if let index {
            guard hits.indices.contains(index) else { throw MarkdownPolicy.stale }
            let range = hits[index]
            change = MarkdownEdit(range: range, replacement: value,
                                  selection: NSRange(location: range.location + value.utf16.count, length: 0))
        } else {
            let body = source as NSString
            guard hits.count * value.utf8.count <= Policy.maxRecord else { throw MarkdownPolicy.limit }
            var combined = ""
            var cursor = first.location
            for range in hits {
                combined += body.substring(with: NSRange(location: cursor, length: range.location - cursor))
                combined += value
                cursor = NSMaxRange(range)
            }
            change = MarkdownEdit(range: NSUnionRange(first, last), replacement: combined,
                                  selection: NSRange(location: first.location + value.utf16.count, length: 0))
        }
        _ = try change.applying(to: text)
        return change
    }
}
