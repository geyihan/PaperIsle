import Foundation

/// A single undoable insertion puts the caret on the first code line. An
/// existing line break after the opener becomes the break after the closer.
enum MarkdownFenceInput {
    private typealias Fences = LiveMarkdown.Fences
    private enum Format {
        static let newline = "\n"
    }

    private struct Row {
        let start: Int
        let content: Int
        let end: Int
        let text: Substring
        let line: Substring
        let quoted: Substring?
        let ending: String

        var body: Substring { quoted ?? line }
        var prefix: Substring { text[..<body.startIndex] }
        var depth: Int { Fences.depth(line, quoted: quoted) }

        init(_ source: NSString, at offset: Int) throws {
            var end = offset, content = offset
            source.getLineStart(nil, end: &end, contentsEnd: &content, for: .init(location: offset, length: .zero))
            guard end > offset, offset <= content, content <= end, end <= source.length else { throw MarkdownPolicy.stale }
            start = offset
            self.content = content
            self.end = end
            text = source.substring(with: NSRange(offset..<content))[...]
            line = text.drop(while: ChecklistSyntax.spaces.contains)
            quoted = LiveMarkdown.quotedContent(in: line)
            ending = source.substring(with: NSRange(content..<end))
        }

        func consume(_ state: inout Fences) -> LiveMarkdown.Block? {
            state.consume(line, quoted: quoted)
        }
    }

    static func isCode(in text: String, selection: NSRange) throws -> Bool {
        try MarkdownPolicy.check(selection, in: text)
        let source = text as NSString
        var state = Fences()
        var offset = Int.zero
        while offset < source.length && offset <= selection.location {
            let row = try Row(source, at: offset)
            let block = row.consume(&state)
            if row.end > selection.location { return block == .code && row.quoted == nil }
            offset = row.end
        }
        return false
    }

    static func edit(in text: String, selection: NSRange) throws -> MarkdownEdit? {
        try MarkdownPolicy.validate(text)
        guard selection.length == .zero, (try? MarkdownPolicy.check(selection, in: text)) != nil else { return nil }
        let source = text as NSString
        var start = Int.zero
        source.getLineStart(&start, end: nil, contentsEnd: nil, for: selection)
        guard start < source.length else { return nil }
        let row = try Row(source, at: start)
        guard selection.location <= row.content, row.quoted != nil || ChecklistParser.Fence(row.body) != nil else { return nil }

        // Only a candidate opener or a quoted code row needs the contextual scan.
        var state = Fences()
        var offset = Int.zero
        var opening: Row?
        while offset < start {
            let prior = try Row(source, at: offset)
            if prior.consume(&state) == .fence, state.isOpen { opening = prior }
            offset = prior.end
        }
        let ending = row.ending.isEmpty
            ? text[..<String.Index(utf16Offset: start, in: text)].last.map(String.init) ?? Format.newline
            : row.ending
        let block = row.consume(&state)
        if block == .code, let opening, opening.quoted != nil,
           selection.location >= start + row.prefix.utf16.count {
            // A bare newline would terminate the surrounding quote and leave
            // the existing closer to be interpreted as a new opener.
            let insertion = ending + opening.prefix
            let edit = MarkdownEdit(range: selection, replacement: insertion,
                                    selection: .init(location: selection.location + insertion.utf16.count, length: .zero))
            _ = try edit.applying(to: text)
            return edit
        }
        guard block == .fence, state.isOpen, let symbol = row.body.first,
              source.substring(with: NSRange(selection.location..<row.content)).allSatisfy(ChecklistSyntax.spaces.contains)
        else { return nil }
        let marker = row.body.prefix { $0 == symbol }
        let codeLine = ending + row.prefix
        var insertion = codeLine
        if try !hasCloser(source, opening: row, state: state) {
            insertion += codeLine + marker
            if row.content == row.end { insertion += ending }
        }
        let caret = NSRange(location: row.content + codeLine.utf16.count, length: .zero)
        let edit = MarkdownEdit(range: .init(location: row.content, length: .zero), replacement: insertion, selection: caret)
        _ = try edit.applying(to: text)
        return edit
    }

    // A bare marker below the caret may start a separate, complete block.
    // Compare the two parses until they agree or the quote / document ends.
    private static func hasCloser(_ source: NSString, opening: Row, state: Fences) throws -> Bool {
        var joined = state, separate = Fences()
        var offset = opening.end
        var closed = false
        let depth = opening.depth
        let marker = opening.body.prefix { $0 == opening.body.first }
        while offset < source.length {
            let row = try Row(source, at: offset)
            offset = row.end
            if row.depth < depth { break }
            guard row.depth == depth else { continue }
            // Choose the parse in which a later language tag actually
            // starts a block, even after several unlabelled siblings.
            if joined.isOpen != separate.isOpen, row.body.hasPrefix(marker),
               CodeSyntax.language(row.body) != nil { return !joined.isOpen }
            if row.consume(&joined) == .fence, !joined.isOpen { closed = true }
            _ = row.consume(&separate)
            if closed && !joined.isOpen && !separate.isOpen { return true }
        }
        return closed && (!joined.isOpen || separate.isOpen)
    }

    /// Read the current source, even when a long note is awaiting layout.
    /// Reuse a blank paragraph, or make room before any following text.
    static func exit(in text: String, selection: NSRange) throws -> MarkdownEdit? {
        try MarkdownPolicy.validate(text)
        guard selection.length == .zero, (try? MarkdownPolicy.check(selection, in: text)) != nil else { return nil }
        let source = text as NSString
        var state = Fences()
        var offset = Int.zero
        var opening: Row?
        while offset < source.length {
            let row = try Row(source, at: offset)
            offset = row.end
            if row.consume(&state) == .fence {
                if state.isOpen {
                    opening = row
                } else if let start = opening, selection.location >= start.end, selection.location <= row.start {
                    let next = offset < source.length ? try Row(source, at: offset) : nil
                    let terminated = !row.ending.isEmpty
                    let insertion = terminated ? (next?.line.isEmpty == false ? row.ending : "") : start.ending
                    let caret = terminated ? offset : offset + insertion.utf16.count
                    let edit = MarkdownEdit(range: .init(location: offset, length: .zero), replacement: insertion,
                                            selection: .init(location: caret, length: .zero))
                    _ = try edit.applying(to: text)
                    return edit
                }
            }
            if !state.isOpen && offset > selection.location { return nil }
        }
        return nil
    }
}
