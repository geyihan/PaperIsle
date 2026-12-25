import Foundation

extension WikiLinks {
    enum Syntax {
        static let opening = "[["
        static let closing = "]]"
        static let brackets = CharacterSet(charactersIn: opening + closing)
        static let spaces: Set<Character> = [" ", "\t"]
        static let backtick: Character = "\u{60}"
        static let tilde: Character = "~"
        static let fenceLength = 3
        static let paragraphBreaks = 2
        static let fallbackEnding = "\n"
    }

    package static let tooMany = Problem("单篇文档关联过多。")

    /// Add just the missing line breaks. Never trim the original text or
    /// convert line endings. Mixed files follow the final existing ending.
    package static func appending(_ label: String, to body: String) -> String {
        let link = Syntax.opening + label + Syntax.closing
        guard !body.isEmpty else { return link }
        let ending = body.last(where: \.isNewline).map(String.init) ?? Syntax.fallbackEnding
        let trailing = body.suffix(Syntax.paragraphBreaks).reversed().prefix(while: \.isNewline).count
        return body + String(repeating: ending, count: Syntax.paragraphBreaks - trailing) + link
    }

    package static let indentation = Syntax.spaces

    package static func validateLabel(_ label: String) throws {
        try Details.validate(label, label: "链接标题", limit: Policy.maxName)
        guard label.rangeOfCharacter(from: Syntax.brackets.union(.newlines)) == nil else {
            throw Problem("链接标题不能含方括号或换行符。")
        }
    }

    /// Callers strip indentation before matching. A closing fence cannot be
    /// shorter than the opener, change delimiter or have a language suffix.
    package struct Fence: Sendable {
        private let symbol: Character
        private let width: Int

        package init?(_ line: Substring) {
            guard let first = line.first, first == Syntax.backtick || first == Syntax.tilde else { return nil }
            let marker = line.prefix { $0 == first }
            guard marker.count >= Syntax.fenceLength else { return nil }
            if first == Syntax.backtick, line[marker.endIndex...].contains(first) { return nil }
            symbol = first
            width = marker.count
        }

        package func ends(at line: Substring) -> Bool {
            guard line.first == symbol else { return false }
            let marker = line.prefix { $0 == symbol }
            return marker.count >= width && line[marker.endIndex...].allSatisfy { $0.isWhitespace }
        }
    }

    /// NSString handles CRLF as one boundary and agrees with the editor's
    /// UTF-16 selections. Preserve empty paragraphs and the final empty line.
    package static func lines(in text: String) -> [String] {
        let source = text as NSString
        var result = [String]()
        var offset = 0
        while offset < source.length {
            var end = offset, content = offset
            source.getLineStart(nil, end: &end, contentsEnd: &content, for: NSRange(location: offset, length: 0))
            result.append(source.substring(with: NSRange(location: offset, length: content - offset)))
            if end == source.length, content < end { result.append("") }
            offset = end
        }
        return result.isEmpty ? [text] : result
    }

    /// Count only labels that can be bound. Repeated spellings in one
    /// document intentionally share one stored target.
    package static func counts(in body: String) throws -> [String: Int] {
        // A document containing only attachments can have an empty body.
        try LibraryFormat.checkBody(body, hasSources: true)
        guard body.contains(Syntax.opening) else { return [:] }
        var result = [String: Int]()
        var fence: Fence?
        for line in lines(in: body) {
            try Task.checkCancellation()
            let content = line.drop(while: Syntax.spaces.contains)
            if let open = fence {
                if open.ends(at: content) { fence = nil }
            } else if let start = Fence(content) {
                fence = start
            } else {
                for (label, _) in spans(in: line) { result[label, default: 0] += 1 }
            }
        }
        return result
    }
}
