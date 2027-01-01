import Foundation
import IsleCore

/// Small, inert lexer for native text views. Highlighting never executes a
/// command, evaluates markup or changes the text used for search and copying.
package enum CodeSyntax {
    package enum Role: Sendable {
        case keyword, string, comment, numeric, command, variable
    }

    package struct Token: Equatable, Sendable {
        package let range: NSRange
        package let role: Role
    }

    private enum Rule {
        static let tagLimit = 32
        static let tagPunctuation: Set<Character> = ["+", "#", ".", "_", "-"]
        static let maxLine = 8_192, maxTokens = 4_096
        static let shells: Set<String> = ["sh", "shell", "shellscript", "bash", "zsh", "fish", "console", "shell-session"]
        static let hashComment: Set<String> = ["py", "python", "ruby", "rb", "yaml", "yml", "toml", "r", "perl"]
        static let dashComment: Set<String> = ["sql", "lua", "haskell"]
        static let keywords: Set<String> = [
            "actor", "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "default",
            "def", "defer", "do", "done", "elif", "else", "enum", "except", "export", "extension", "false",
            "fi", "final", "finally", "fn", "for", "from", "func", "function", "go", "guard", "if", "import",
            "in", "interface", "internal", "is", "lambda", "let", "match", "new", "nil", "none", "null", "of",
            "package", "pass", "private", "protocol", "public", "raise", "return", "self", "static", "struct",
            "switch", "then", "this", "throw", "throws", "true", "try", "type", "undefined", "var", "void",
            "chan", "fallthrough", "goto", "map", "range", "while", "with", "yield", "select", "order", "by", "group", "having", "where", "join", "insert",
            "into", "create", "table", "delete", "values", "and", "or", "not", "end", "update", "set", "limit"
        ]
        static let shellSeparators: Set<String> = ["|", ";", "&&", "||"]
        static let literal: Set<Character> = ["\u{22}", "'", "\u{60}"]
        static let dollar: Character = "$", flag: Character = "-"
        static let hash = "#", dash = "--", slash = "//", call: unichar = 40
        // Alternatives consume at least one character. Escapes and quote
        // contents are disjoint, including for unfinished string literals.
        static let lexer = try? NSRegularExpression(pattern:
            #""(?:[^"\\]|\\.)*"?|'(?:[^'\\]|\\.)*'?|\x60[^\x60]*\x60?|//|--|#|\$\{?\w+\}?|&&|\|\||[;|]|-?[A-Za-z_][A-Za-z_0-9-]*|\d+(?:\.\d+)*"#)
    }

    package static func language(_ opening: Substring) -> String? {
        guard WikiLinks.Fence(opening) != nil, let symbol = opening.first else { return nil }
        let tail = opening.drop(while: { $0 == symbol }).drop(while: \.isWhitespace)
        let tag = tail.prefix { !$0.isWhitespace }
        guard !tag.isEmpty, tag.utf8.count <= Rule.tagLimit,
              tag.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || Rule.tagPunctuation.contains($0)) })
        else { return nil }
        return tag.lowercased()
    }

    package static func tokens(in text: NSString, range: NSRange, language: String?) -> [Token] {
        guard let language, let lexer = Rule.lexer, range.location >= .zero, range.length > .zero,
              range.location <= text.length, range.length <= text.length - range.location,
              range.length <= Policy.maxRecord else { return [] }
        let shell = Rule.shells.contains(language)
        let comment = shell || Rule.hashComment.contains(language) ? Rule.hash :
            Rule.dashComment.contains(language) ? Rule.dash : Rule.slash
        var output = [Token]()
        var offset = range.location
        while offset < NSMaxRange(range) {
            if Task.isCancelled { return [] }
            var end = offset, limit = offset
            text.getLineStart(nil, end: &end, contentsEnd: &limit, for: NSRange(location: offset, length: .zero))
            guard end > offset, offset <= limit else { return [] }
            let line = NSRange(offset..<min(limit, NSMaxRange(range)))
            offset = end
            guard line.length > .zero, line.length <= Rule.maxLine else { continue }
            // Only copy this line. The storage may belong to a very long
            // document and AppKit indexes it in UTF-16 code units.
            let source = text.substring(with: line)
            let local = source as NSString
            var command = shell
            for match in lexer.matches(in: source, range: NSRange(location: .zero, length: line.length)) {
                guard output.count < Rule.maxTokens else { return output }
                let word = local.substring(with: match.range)
                guard let first = word.first else { continue }
                let row = NSRange(location: match.range.location + line.location, length: match.range.length)
                if word == comment {
                    output.append(Token(range: NSRange(row.location..<NSMaxRange(line)), role: .comment))
                    break
                }
                let role: Role
                if Rule.literal.contains(first) { role = .string }
                else if first == Rule.dollar { role = .variable }
                else if first.isNumber { role = .numeric }
                else if shell, Rule.shellSeparators.contains(word) { command = true; continue }
                else if command { role = .command; command = false }
                else if shell, first == Rule.flag { role = .variable }
                else if !shell, Rule.keywords.contains(word.lowercased()) { role = .keyword }
                else if !shell, NSMaxRange(row) < NSMaxRange(line), text.character(at: NSMaxRange(row)) == Rule.call {
                    role = .command
                } else { continue }
                output.append(Token(range: row, role: role))
            }
        }
        return output
    }
}
