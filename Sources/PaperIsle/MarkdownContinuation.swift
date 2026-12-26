import Foundation

/// Structured keystrokes are single, reversible plain-text edits.
enum MarkdownContinuation {
    enum Action { case newline, backspace, lineBreak }

    private typealias Syntax = ChecklistSyntax
    private enum Format {
        static let newline = "\n", carriageReturn: Character = "\r"
        static let zero = "0", step = 1
        static let delimiters = CharacterSet(charactersIn: MarkdownFormat.code.rawValue + MarkdownFormat.strike.rawValue)
    }

    static func edit(in text: String, selection: NSRange, action: Action = .newline) throws -> MarkdownEdit? {
        try MarkdownPolicy.validate(text)
        guard selection.length == .zero, (try? MarkdownPolicy.check(selection, in: text)) != nil else { return nil }
        let source = text as NSString
        var start = Int.zero, end = Int.zero, content = Int.zero
        source.getLineStart(&start, end: &end, contentsEnd: &content, for: selection)
        let range = NSRange(location: start, length: content - start)
        guard selection.location <= content, let indices = Range(range, in: text) else { return nil }
        let line = text[indices]
        let previous = text[..<line.startIndex].last
        func ending() -> String {
            content < end
                ? source.substring(with: NSRange(content..<end))
                : previous.map(String.init) ?? Format.newline
        }
        if action == .lineBreak {
            let change = replacing(selection, with: ending())
            _ = try change.applying(to: text)
            return change
        }

        let offset = selection.location - start
        guard offset > .zero, let prefix = Prefix.recoveringMarker(line, in: text) ?? Prefix(line) else { return nil }
        if prefix.empty, let digits = prefix.digitsEnd {
            guard action == .backspace ? offset >= digits : offset > digits else { return nil }
        } else {
            guard offset >= prefix.width, action != .backspace || offset == prefix.width else { return nil }
        }
        guard !protected(source, through: range) else { return nil }
        let change: MarkdownEdit
        if prefix.empty {
            // Removing a marker between a lone CR and a lone LF would turn
            // two breaks into one and strand the caret inside that character.
            if prefix.outer.isEmpty, previous == Format.carriageReturn, content < end,
               source.substring(with: NSRange(location: content, length: end - content)) == Format.newline {
                return nil
            }
            change = replacing(range, with: prefix.outer)
        } else if action == .backspace {
            change = replacing(NSRange(start..<selection.location), with: prefix.outer)
        } else {
            guard let next = prefix.next else { return nil }
            let insertion = replacing(selection, with: ending() + next)
            change = renumber(in: source, from: end, expected: prefix.successor, after: insertion)
        }
        _ = try change.applying(to: text)
        return change
    }

    private static func replacing(_ range: NSRange, with replacement: String) -> MarkdownEdit {
        let caret = NSRange(location: range.location + replacement.utf16.count, length: .zero)
        return MarkdownEdit(range: range, replacement: replacement, selection: caret)
    }

    // Only shift the exact same-level sequence displaced by this Return.
    // A restarted number, different punctuation, indentation or a blank ends it.
    private static func renumber(in source: NSString, from end: Int, expected: String?,
                                 after insertion: MarkdownEdit) -> MarkdownEdit {
        var expected = expected
        var offset = end
        var copied = insertion.range.location
        var replacement = insertion.replacement
        while let marker = expected, offset < source.length {
            var next = offset, content = offset
            source.getLineStart(nil, end: &next, contentsEnd: &content, for: NSRange(location: offset, length: .zero))
            guard next > offset else { break }
            let row = source.substring(with: NSRange(offset..<content))
            guard row.hasPrefix(marker), let prefix = Prefix(row[...]), prefix.number == marker,
                  let successor = prefix.successor else { break }
            replacement += source.substring(with: NSRange(copied..<offset)) + successor
            copied = offset + marker.utf16.count
            offset = next
            expected = successor
        }
        return MarkdownEdit(range: NSRange(insertion.range.location..<copied),
                            replacement: replacement, selection: insertion.selection)
    }

    private struct Prefix {
        let width: Int
        let empty: Bool
        let next: String?
        let outer: String
        private(set) var digitsEnd: Int?
        private(set) var number: String?
        private(set) var successor: String?

        // Older edits could leave "4." without a space. Only recover an
        // exact continuation of the preceding item, including indentation.
        static func recoveringMarker(_ line: Substring, in text: String) -> Prefix? {
            guard let last = line.last, LiveMarkdown.isNumberEnd(last),
                  let breakIndex = text[..<line.startIndex].indices.last else { return nil }
            let before = text[..<breakIndex]
            let start = before.lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
            let preceding = before[start...]
            guard let prior = Prefix(preceding), !prior.empty, let next = prior.next,
                  next.hasPrefix(line), next.dropFirst(line.count).allSatisfy(Syntax.spaces.contains) else { return nil }
            return Prefix(next[...])
        }

        init?(_ line: Substring) {
            let stripped = line.drop(while: Syntax.spaces.contains)
            let quoted = LiveMarkdown.quotedContent(in: stripped)
            let item = quoted ?? stripped
            let lead = line[..<item.startIndex]
            let tail: Substring
            let marker: String?
            if let bullet = item.first, Syntax.bullets.contains(bullet),
               let space = item.dropFirst().first, Syntax.spaces.contains(space) {
                marker = String(bullet)
                tail = item.dropFirst()
            } else if let digits = LiveMarkdown.orderedMarker(in: item),
                      let value = Int(digits), let punctuation = item[digits.endIndex...].first {
                // The shared grammar accepts at most nine ASCII digits.
                // Stop before emitting a marker outside that grammar.
                let number = String(value + Format.step)
                let padding = String(repeating: Format.zero, count: max(.zero, digits.count - number.count))
                marker = number.count <= LiveMarkdown.maxOrderedDigits ? padding + number + String(punctuation) : nil
                tail = item[digits.endIndex...].dropFirst()
                digitsEnd = line[..<digits.endIndex].utf16.count
                self.number = String(lead) + String(digits) + String(punctuation)
                successor = marker.map { String(lead) + $0 }
            } else {
                guard quoted != nil, let symbol = stripped.first, let last = lead.lastIndex(of: symbol) else { return nil }
                width = lead.utf16.count
                empty = item.isEmpty
                next = String(lead)
                outer = last == stripped.startIndex ? "" : String(line[..<last])
                return
            }

            var body = tail.drop(while: Syntax.spaces.contains)
            var space = String(tail[..<body.startIndex])
            if let box = Syntax.marker(in: body) {
                digitsEnd = nil
                let closing = box.dropFirst()
                body = closing.dropFirst().drop(while: Syntax.spaces.contains)
                space += String(Syntax.opening) + Syntax.pending + closing[..<body.startIndex]
            }
            width = line[..<body.startIndex].utf16.count
            empty = body.allSatisfy(\.isWhitespace)
            next = marker.map { String(lead) + $0 + space }
            outer = quoted == nil ? "" : String(lead)
        }
    }

    /// Share the renderer's fence state without parsing inline spans during
    /// a keystroke. Plain notes need no line-by-line scan.
    private static func protected(_ source: NSString, through target: NSRange) -> Bool {
        let prefix = NSRange(location: .zero, length: NSMaxRange(target))
        guard source.rangeOfCharacter(from: Format.delimiters, options: [], range: prefix).location != NSNotFound
        else { return false }
        var fences = LiveMarkdown.Fences()
        var offset = Int.zero
        while offset <= target.location {
            var end = offset, content = offset
            source.getLineStart(nil, end: &end, contentsEnd: &content, for: .init(location: offset, length: .zero))
            guard end > offset else { return true }
            let row = source.substring(with: .init(location: offset, length: content - offset))
            let line = row.drop(while: Syntax.spaces.contains)
            let block = fences.consume(line, quoted: LiveMarkdown.quotedContent(in: line))
            if offset == target.location { return block != nil }
            offset = end
        }
        return true
    }
}
