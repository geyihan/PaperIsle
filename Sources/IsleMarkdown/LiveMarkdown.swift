import Foundation
import IsleCore

/// Read-only source coordinates for the editor. Never replace characters or
/// resolve a link. Every exposed boundary is an absolute UTF-16 offset.
package struct LiveMarkdown: Sendable {
    package enum Block: Equatable, Sendable {
        case body, heading(Int), quote, bullet, ordered, task(Bool), fence, code, rule
    }

    package enum Style: Equatable, Sendable {
        case bold, italic, code, strike, link, highlight, formula
    }

    package struct Span: Equatable, Sendable {
        package let range: NSRange
        package let content: NSRange
        package let style: Style
    }

    package struct Line: Equatable, Sendable {
        package let range: NSRange
        package let prefix: NSRange?
        package let block: Block
        package let spans: [Span]

        package init(range: NSRange, prefix: NSRange?, block: Block, spans: [Span]) {
            self.range = range
            self.prefix = prefix
            self.block = block
            self.spans = spans
        }
    }

    private enum Syntax {
        static let quote: Character = ">"
        static let numberEnds: Set<Character> = [".", ")"]
        static let escape: Character = "\\", tick: Character = "\u{60}"
        static let star: Character = "*", underscore: Character = "_", tilde: Character = "~"
        static let equal: Character = "=", dollar: Character = "$"
        static let horizontal: Set<Character> = [star, underscore, "-"]
        static let image: Character = "!", destination: Character = "(", end: Character = ")"
        static let markers: Set<Character> = [star, underscore, tilde, tick, equal, dollar, ChecklistSyntax.opening]
        static let single = 1, double = 2, triple = 3
        // Restrict styling, never the text. Pathological unmatched runs must
        // not grow an unbounded stack or hide the rest of a long paragraph.
        static let maxNesting = 32, maxInlineUnits = 8_192
    }

    package static let maxOrderedDigits = 9
    package let lines: [Line]
    package let tables: [MarkdownTable]
    package let codeBlocks: [LiveCodeBlock]
    package let spacers: [LiveCodeBlock.Spacer]

    /// Rendering and Return must agree on whether a line is source code.
    /// A deeper quote cannot close a fence, and a fence inside a quote
    /// stops protecting lines after that quote ends.
    package struct Fences {
        private var open: (fence: ChecklistParser.Fence, depth: Int)?
        package var isOpen: Bool { open != nil }

        package init() {}

        package static func depth(_ line: Substring, quoted: Substring?) -> Int {
            line[..<(quoted ?? line).startIndex].lazy.filter { $0 == Syntax.quote }.count
        }

        package mutating func consume(_ line: Substring, quoted: Substring?) -> Block? {
            let body = quoted ?? line
            let depth = Self.depth(line, quoted: quoted)
            if let active = open, depth >= active.depth {
                guard depth == active.depth, active.fence.ends(at: body) else { return .code }
                open = nil
                return .fence
            }
            open = ChecklistParser.Fence(body).map { ($0, depth) }
            return open == nil ? nil : .fence
        }
    }

    package init(_ source: String) throws {
        try Task.checkCancellation()
        tables = try MarkdownTable.parse(source)
        var currentTable = tables.startIndex
        let text = source as NSString
        var output = [Line](), offset = Int.zero
        var blocks = [LiveCodeBlock](), spaces = [LiveCodeBlock.Spacer]()
        var opener: (range: NSRange, language: String?)?
        var fences = Fences()
        while offset < text.length {
            try Task.checkCancellation()
            var end = offset, contentEnd = offset
            text.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: offset, length: .zero))
            guard offset <= contentEnd, contentEnd <= end, offset < end, end <= text.length else {
                throw MarkdownPolicy.stale
            }
            let range = NSRange(location: offset, length: end - offset)
            let row = text.substring(with: NSRange(location: offset, length: contentEnd - offset))
            let line = row.drop(while: ChecklistSyntax.spaces.contains)
            let quoted = Self.quotedContent(in: line)
            let protected = fences.consume(line, quoted: quoted)
            if protected == .fence {
                // Folding needs a confirmed pair. Quoted and incomplete
                // blocks stay literal, as do malformed closing markers.
                if fences.isOpen {
                    opener = quoted == nil ? (range, CodeSyntax.language(line)) : nil
                } else if let start = opener {
                    let code = NSRange(NSMaxRange(start.range)..<offset)
                    blocks.append(LiveCodeBlock(opening: start.range, closing: range, language: start.language,
                                                tokens: CodeSyntax.tokens(in: text, range: code, language: start.language)))
                    spaces.append(.init(range: start.range, kind: .header))
                    spaces.append(.init(range: range, kind: .edge))
                    opener = nil
                }
            } else if protected == nil {
                opener = nil
                if contentEnd == offset { spaces.append(.init(range: range, kind: .blank)) }
            }
            while currentTable < tables.count && NSMaxRange(tables[currentTable].range) <= offset {
                currentTable += 1
            }
            if currentTable < tables.count, NSLocationInRange(offset, tables[currentTable].range) {
                // Keep table cells literal. The grid owns their presentation.
                output.append(Line(range: range, prefix: nil, block: .body, spans: []))
            } else if let block = protected {
                output.append(Line(range: range, prefix: nil, block: block, spans: []))
            } else {
                let (block, body) = Self.classify(line, quoted: quoted)
                let start = offset + row[..<line.startIndex].utf16.count
                let width = line[..<body.startIndex].utf16.count
                let prefix = width > .zero ? NSRange(location: start, length: width) : nil
                let spans = try Inline.parse(body, start: start + width)
                output.append(Line(range: range, prefix: prefix, block: block, spans: spans))
            }
            offset = end
            if end == text.length && contentEnd < end {
                // A caret immediately after the last newline belongs to a new line.
                output.append(Line(range: NSRange(location: end, length: .zero), prefix: nil,
                                   block: fences.consume("", quoted: nil) ?? .body, spans: []))
            }
        }
        if output.isEmpty {
            output.append(Line(range: NSRange(location: .zero, length: .zero), prefix: nil, block: .body, spans: []))
        }
        try Task.checkCancellation()
        lines = output
        codeBlocks = blocks
        spacers = spaces
    }

    package static func isNumberEnd(_ character: Character) -> Bool { Syntax.numberEnds.contains(character) }

    /// Keep the original digits, including leading zeros, for continued lists.
    package static func orderedMarker(in line: Substring) -> Substring? {
        let digits = line.prefix(maxOrderedDigits).prefix { $0.isASCII && $0.isNumber }
        let rest = line[digits.endIndex...]
        guard !digits.isEmpty, let separator = rest.first, isNumberEnd(separator),
              let gap = rest.dropFirst().first, ChecklistSyntax.spaces.contains(gap) else { return nil }
        return digits
    }

    package static func quotedContent(in line: Substring) -> Substring? {
        var body = line
        while body.first == Syntax.quote, let gap = body.dropFirst().first, ChecklistSyntax.spaces.contains(gap) {
            body = body.dropFirst().drop(while: ChecklistSyntax.spaces.contains)
        }
        return body.startIndex == line.startIndex ? nil : body
    }

    package static func isRule(_ line: Substring) -> Bool {
        guard let first = line.first, Syntax.horizontal.contains(first) else { return false }
        // The bold toolbar inserts an empty pair at the caret. It must stay
        // editable as emphasis when focus temporarily leaves that line.
        if first == Syntax.star && line == MarkdownFormat.bold.rawValue + MarkdownFormat.bold.rawValue { return false }
        var count = Int.zero
        for c in line {
            if c == first { count += 1 }
            else if !ChecklistSyntax.spaces.contains(c) { return false }
        }
        return count >= Syntax.triple
    }

    private static func classify(_ line: Substring, quoted: Substring?) -> (Block, Substring) {
        typealias Check = ChecklistSyntax
        guard let first = line.first else { return (.body, line) }
        if let quoted { return (.quote, quoted) }
        if isRule(line) { return (.rule, line[line.endIndex...]) }
        if first == MarkdownHeading.headingPrefix {
            if let heading = MarkdownHeading.parse(String(line)) {
                return (.heading(heading.depth), line.dropFirst(heading.depth).drop(while: \.isWhitespace))
            }
            // A newly inserted heading already needs its typing font before
            // the first word is entered. It is not a reader outline entry yet.
            let marks = line.prefix { $0 == MarkdownHeading.headingPrefix }
            let tail = line[marks.endIndex...]
            if marks.count <= MarkdownHeading.maxHeadingDepth, !tail.isEmpty, tail.allSatisfy(\.isWhitespace) {
                return (.heading(marks.count), line[line.endIndex...])
            }
        }
        if Check.bullets.contains(first), let gap = line.dropFirst().first, Check.spaces.contains(gap) {
            let rest = line.dropFirst().drop(while: Check.spaces.contains)
            if let marker = Check.marker(in: rest), let mark = marker.first {
                let body = marker.dropFirst().dropFirst().drop(while: Check.spaces.contains)
                let tail = body.allSatisfy(\.isWhitespace) ? line[line.endIndex...] : body
                return (.task(Check.checked.contains(String(mark))), tail)
            }
            return (.bullet, rest)
        }
        if let digits = orderedMarker(in: line) {
            return (.ordered, line[digits.endIndex...].dropFirst().drop(while: Check.spaces.contains))
        }
        return (.body, line)
    }
}

private extension LiveMarkdown {
    struct Inline {
        private struct Opener {
            let start: Int
            let width: Int
            let style: Style
            let slot: Int
        }

        private let characters: [Character]
        private let offsets: [Int]
        private var pairs = [Int: Int]()
        private var stack = [Opener]()
        private var spans = [Span?]()
        private var lastLinkEnd = Int.zero

        static func parse(_ body: Substring, start: Int) throws -> [Span] {
            guard body.contains(where: Syntax.markers.contains) else { return [] }
            var scanner = Self(body, start: start)
            try scanner.indexPairs()
            return try scanner.scan()
        }

        private init(_ body: Substring, start: Int) {
            // Array indices are whole graphemes, not individual UTF-16 units.
            // Store the final offset too, so every half-open range is O(1).
            characters = Array(body)
            var offsets = [start], location = start
            offsets.reserveCapacity(characters.count + 1)
            for character in characters {
                location += character.utf16.count
                offsets.append(location)
            }
            self.offsets = offsets
        }

        private func run(at index: Int) -> Int {
            var end = index + 1
            while end < characters.count && characters[end] == characters[index] { end += 1 }
            return end - index
        }

        /// A tick run only closes a run of exactly the same length. Pair
        /// parentheses once too, so repeated incomplete links never rescan a suffix.
        private mutating func indexPairs() throws {
            var previous = [Int: Int](), parentheses = [Int]()
            var dollars = [Int: Int]()
            var index = Int.zero
            while index < characters.count {
                try Task.checkCancellation()
                switch characters[index] {
                case Syntax.escape:
                    index += Syntax.double
                    continue
                case Syntax.tick:
                    let width = run(at: index)
                    if let left = previous.updateValue(index, forKey: width) { pairs[left] = index }
                    index += width
                    continue
                case Syntax.dollar:
                    let width = run(at: index)
                    if width <= Syntax.double, let left = dollars.updateValue(index, forKey: width) {
                        pairs[left] = index
                    }
                    index += width
                    continue
                case Syntax.destination: parentheses.append(index)
                case Syntax.end:
                    if let left = parentheses.popLast() { pairs[left] = index }
                default: break
                }
                index += 1
            }
        }

        private mutating func scan() throws -> [Span] {
            var index = Int.zero
            while index < characters.count {
                try Task.checkCancellation()
                let symbol = characters[index]
                switch symbol {
                case Syntax.escape:
                    index += Syntax.double
                case Syntax.tick:
                    let width = run(at: index)
                    if let close = pairs[index] {
                        let end = close + width
                        spans.append(span(.code, index, index + width, close, end))
                        index = end
                    } else { index += width }
                case ChecklistSyntax.opening:
                    open(.link, at: index, width: Syntax.single)
                    index += 1
                case ChecklistSyntax.closing:
                    index = closeLabel(at: index)
                case Syntax.dollar:
                    let width = run(at: index)
                    let first = index + width
                    guard let close = pairs[index], first < close,
                          !characters[first].isWhitespace, !characters[close - Syntax.single].isWhitespace,
                          close + width == characters.count || !characters[close + width].isNumber,
                          let formula = span(.formula, index, first, close, close + width),
                          FormulaText.render(String(characters[first..<close])) != nil else {
                        index = first
                        continue
                    }
                    spans.append(formula)
                    index = close + width
                case Syntax.star, Syntax.underscore, Syntax.tilde, Syntax.equal:
                    let width = run(at: index)
                    emphasis(at: index, symbol: symbol, width: width)
                    index += width
                default: index += 1
                }
                if stack.count > Syntax.maxNesting { return [] }
            }
            return spans.compactMap { $0 }
        }

        private func span(_ style: Style, _ start: Int, _ first: Int, _ last: Int, _ end: Int) -> Span? {
            guard start >= .zero, start < first, first < last, last < end, end <= characters.count,
                  offsets[end] - offsets[start] <= Syntax.maxInlineUnits else { return nil }
            return Span(range: NSRange(location: offsets[start], length: offsets[end] - offsets[start]),
                        content: NSRange(location: offsets[first], length: offsets[last] - offsets[first]),
                        style: style)
        }

        // Reserve in opening order. Unmatched delimiters leave no style and
        // outer spans are applied before their children without a final sort.
        private mutating func open(_ style: Style, at start: Int, width: Int) {
            stack.append(Opener(start: start, width: width, style: style, slot: spans.count))
            spans.append(nil)
        }

        private mutating func closeLabel(at index: Int) -> Int {
            let next = index + 1
            guard let position = stack.lastIndex(where: { $0.style == .link }) else { return next }
            let label = stack[position]
            stack.removeSubrange(position...)
            guard next < characters.count, characters[next] == Syntax.destination,
                  let close = pairs[next] else { return next }
            let end = close + 1, first = label.start + label.width
            // Images, nested links and malformed destinations stay literal.
            // In particular, never interpret markup inside a URL.
            guard label.start >= lastLinkEnd, label.start == .zero || characters[label.start - 1] != Syntax.image,
                  let link = span(.link, label.start, first, index, end),
                  !characters[first..<index].allSatisfy(\.isWhitespace),
                  validDestination((next + 1)..<close) else { return end }
            spans[label.slot] = link
            lastLinkEnd = end
            return end
        }

        private func validDestination(_ range: Range<Int>) -> Bool {
            guard !range.isEmpty else { return false }
            var index = range.lowerBound
            while index < range.upperBound {
                if characters[index] == Syntax.escape { index += Syntax.double; continue }
                if characters[index].isWhitespace { return false }
                index += 1
            }
            return true
        }

        private mutating func emphasis(at index: Int, symbol: Character, width: Int) {
            guard width <= Syntax.triple,
                  (symbol != Syntax.tilde && symbol != Syntax.equal) || width == Syntax.double else { return }
            let end = index + width
            let left = index > .zero ? characters[index - 1] : nil
            let right = end < characters.count ? characters[end] : nil
            func word(_ c: Character?) -> Bool {
                guard let c, c.isASCII else { return false }
                return c.isLetter || c.isNumber
            }
            if symbol == Syntax.underscore && word(left) && word(right) { return }
            let canOpen = right?.isWhitespace == false
            let canClose = left?.isWhitespace == false
            var cursor = index
            if canClose {
                // A closing triple may finish nested bold and italic in
                // either order. Never match through another open style.
                var remaining = width
                for opener in stack.reversed() {
                    guard characters[opener.start] == symbol, opener.width <= remaining else { break }
                    remaining -= opener.width
                    if remaining == .zero { break }
                }
                if remaining != .zero && !canOpen { return }
                while cursor < end - remaining, let opener = stack.popLast() {
                    let boundary = cursor + opener.width
                    spans[opener.slot] = span(opener.style, opener.start, opener.start + opener.width, cursor, boundary)
                    cursor = boundary
                }
            }
            guard canOpen, cursor < end else { return }
            let count = end - cursor
            if count == Syntax.triple {
                open(.italic, at: cursor, width: Syntax.single)
                open(.bold, at: cursor + Syntax.single, width: Syntax.double)
            } else {
                let style: Style = symbol == Syntax.equal ? .highlight :
                    symbol == Syntax.tilde ? .strike : count == Syntax.double ? .bold : .italic
                open(style, at: cursor, width: count)
            }
        }
    }
}
