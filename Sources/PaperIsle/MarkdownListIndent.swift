import Foundation

enum MarkdownListIndent {
    private static let indentSpace: Character = " "
    private static let indentTab: Character = "\t"
    private static let indentWidth = 2
    private static let tabOutdentWidth = 1
    private static let indentUnit = String(repeating: indentSpace, count: indentWidth)

    /// Match the editor's indentation unit. Mixed indentation is ambiguous
    /// when constructing an external hierarchy and must not be rounded.
    static func level(_ prefix: String) -> Int? {
        if prefix.allSatisfy({ $0 == indentTab }) { return prefix.count }
        guard prefix.allSatisfy({ $0 == indentSpace }), prefix.count.isMultiple(of: indentWidth)
        else { return nil }
        return prefix.count / indentWidth
    }

    private struct LineEdit {
        let location: Int
        let removed: Int
        let inserted: Int
    }

    static func edit(in text: String, selection: NSRange, outdent: Bool) throws -> MarkdownEdit? {
        try MarkdownPolicy.validate(text)
        try MarkdownPolicy.check(selection, in: text)

        let source = text as NSString
        guard source.length > .zero else { return nil }

        var targetStart = selection.location
        var targetEnd = NSMaxRange(selection)
        if selection.length == .zero {
            var lineStart = Int.zero
            var lineEnd = Int.zero
            source.getLineStart(&lineStart, end: &lineEnd, contentsEnd: nil, for: selection)
            targetStart = lineStart
            targetEnd = lineEnd
        }

        var fences = LiveMarkdown.Fences()
        var edits: [LineEdit] = []
        var offset = Int.zero

        while offset < targetEnd {
            var end = offset
            var content = offset
            source.getLineStart(nil, end: &end, contentsEnd: &content, for: .init(location: offset, length: .zero))
            guard end > offset else { return nil }

            let row = source.substring(with: .init(location: offset, length: content - offset))
            let line = row.drop(while: ChecklistSyntax.spaces.contains)
            let quoted = LiveMarkdown.quotedContent(in: line)
            let block = fences.consume(line, quoted: quoted)

            if end > targetStart {
                guard block == nil, quoted == nil, isListItem(line) else { return nil }
                let removed = outdent ? removedCount(in: row) : .zero
                let inserted = outdent ? .zero : indentWidth
                if removed > .zero || inserted > .zero {
                    edits.append(LineEdit(location: offset, removed: removed, inserted: inserted))
                }
            }

            offset = end
        }

        guard let first = edits.first, let last = edits.last else { return nil }

        let rangeStart = first.location
        let rangeEnd = last.location + last.removed
        var replacement = String()
        var cursor = rangeStart
        for item in edits {
            if item.location > cursor {
                replacement += source.substring(with: .init(location: cursor, length: item.location - cursor))
            }
            if item.inserted > .zero {
                replacement += indentUnit
            }
            cursor = item.location + item.removed
        }

        let mappedStart = mapOffset(selection.location, edits: edits)
        let mappedEnd = mapOffset(NSMaxRange(selection), edits: edits)
        let edit = MarkdownEdit(
            range: .init(location: rangeStart, length: rangeEnd - rangeStart),
            replacement: replacement,
            selection: .init(location: mappedStart, length: mappedEnd - mappedStart)
        )
        _ = try edit.applying(to: text)
        return edit
    }

    private static func isListItem(_ line: Substring) -> Bool {
        if LiveMarkdown.isRule(line) { return false }
        if let first = line.first, ChecklistSyntax.bullets.contains(first) {
            let rest = line.dropFirst()
            return rest.isEmpty || rest.first.map(ChecklistSyntax.spaces.contains) == true
        }
        return LiveMarkdown.orderedMarker(in: line) != nil
    }

    private static func removedCount(in line: String) -> Int {
        guard let first = line.first else { return .zero }
        if first == indentTab { return tabOutdentWidth }
        var count = Int.zero
        for character in line {
            guard character == indentSpace, count < indentWidth else { break }
            count += 1
        }
        return count
    }

    private static func mapOffset(_ offset: Int, edits: [LineEdit]) -> Int {
        var delta = Int.zero
        for item in edits {
            let removedEnd = item.location + item.removed
            if offset < item.location {
                break
            } else if offset >= removedEnd {
                delta += item.inserted - item.removed
            } else {
                return item.location + delta + item.inserted
            }
        }
        return offset + delta
    }
}
