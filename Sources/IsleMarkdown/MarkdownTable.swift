import Foundation
import IsleCore

package enum MarkdownTablePolicy {
    package static let maxColumns = 8
    package static let maxRows = 30  // Includes the header, excludes the delimiter line.
    package static let maxOutputRows = Policy.maxNote
    package static let maxCell = 512

    fileprivate static let maxIndent = 3
    package static let minDashes = 3
    package static let pipe: Character = "|", escape: Character = "\\"
    package static let colon: Character = ":", dash: Character = "-"
    package static let space: Character = " ", quote: Character = ">"
    private static let invalidCell = CharacterSet.controlCharacters.union(.newlines)

    package static func accepts(_ text: String) -> Bool {
        text.utf8.count <= Policy.maxRecord && text.count <= maxCell &&
            text.rangeOfCharacter(from: invalidCell) == nil
    }
}

/// A local projection of a complete, rectangular Markdown table. Only source
/// coordinates identify a table, even when two tables have identical content.
package struct MarkdownTable: Equatable, Sendable {
    package enum Alignment: String, CaseIterable, Sendable {
        case natural, left, center, right
    }

    package let range: NSRange
    package let lineRanges: [NSRange]
    package let rows: [[String]]
    package let alignments: [Alignment]

    package init(range: NSRange, lineRanges: [NSRange], rows: [[String]], alignments: [Alignment]) {
        self.range = range
        self.lineRanges = lineRanges
        self.rows = rows
        self.alignments = alignments
    }

    private typealias Policy = MarkdownTablePolicy
    private struct Field {
        let range: NSRange
        let value: String
    }

    private enum Record {
        case boundary
        case malformed
        case cells([Field])
    }

    package static func parse(_ source: String, forOutput: Bool = false) throws -> [MarkdownTable] {
        try Task.checkCancellation()
        try MarkdownPolicy.validate(source)
        guard source.contains(Policy.pipe) else { return [] }
        let text = source as NSString
        var offset = Int.zero, fences = LiveMarkdown.Fences()
        var scan = Scan(limit: forOutput ? Policy.maxOutputRows : Policy.maxRows)
        while offset < text.length {
            try Task.checkCancellation()
            var end = offset, contentEnd = offset
            text.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: offset, length: .zero))
            guard offset < end, end <= text.length, contentEnd >= offset, contentEnd <= end else {
                throw MarkdownPolicy.stale
            }
            let range = NSRange(location: offset, length: contentEnd - offset)
            let line = text.substring(with: range)
            let stripped = line.drop(while: ChecklistSyntax.spaces.contains)
            let quoted = LiveMarkdown.quotedContent(in: stripped)
            if fences.consume(stripped, quoted: quoted) != nil {
                scan.finish()
            } else {
                scan.consume(split(line, stripped: stripped), at: range)
            }
            offset = end
        }
        scan.finish()
        try Task.checkCancellation()
        return scan.tables
    }

    /// Ranges for editing a single original line, measured from its first
    /// character including any indentation. Empty cells sit at the right edge.
    package static func fields(in line: String) -> [NSRange]? {
        guard (try? MarkdownPolicy.validate(line)) != nil else { return nil }
        let stripped = line.drop(while: ChecklistSyntax.spaces.contains)
        guard ChecklistParser.Fence(stripped) == nil, case .cells(let fields) = split(line, stripped: stripped)
        else { return nil }
        return fields.map(\.range)
    }

    package static func escape(_ value: String) -> String {
        var output = ""
        for character in value {
            if character == Policy.pipe || character == Policy.escape { output.append(Policy.escape) }
            output.append(character)
        }
        return output
    }

    // Preserve other Markdown escapes and literal backslashes in paths.
    package static func decode(_ raw: Substring) -> String {
        guard raw.contains(Policy.escape) else { return String(raw) }
        var output = "", escaped = false
        for character in raw {
            if escaped {
                if character != Policy.pipe && character != Policy.escape { output.append(Policy.escape) }
                output.append(character)
                escaped = false
            } else if character == Policy.escape {
                escaped = true
            } else {
                output.append(character)
            }
        }
        if escaped { output.append(Policy.escape) }
        return output
    }

    private static func split(_ line: String, stripped: Substring) -> Record {
        let indentation = line[..<stripped.startIndex]
        guard let first = stripped.first, first != Policy.quote,
              indentation.count <= Policy.maxIndent, indentation.allSatisfy({ $0 == Policy.space }),
              LiveMarkdown.orderedMarker(in: stripped) == nil else { return .boundary }
        if ChecklistSyntax.bullets.contains(first), let gap = stripped.dropFirst().first,
           ChecklistSyntax.spaces.contains(gap) { return .boundary }
        if first == MarkdownHeading.headingPrefix, MarkdownHeading.parse(String(stripped)) != nil { return .boundary }

        var body = stripped
        while let tail = body.last, ChecklistSyntax.spaces.contains(tail) { body.removeLast() }

        // Even runs leave the pipe structural. An odd final backslash quotes
        // it, including in inline markup. Split only at whole Swift characters.
        var cuts = [String.Index](), escaped = false
        for index in body.indices {
            let symbol = body[index]
            if symbol == Policy.escape {
                escaped.toggle()
                continue
            }
            if symbol == Policy.pipe && !escaped {
                cuts.append(index)
                if cuts.count > Policy.maxColumns + 1 { return .malformed }
            }
            escaped = false
        }
        // A single-column row needs at least one outer pipe. Bare prose and
        // Setext headings can never become cells of a neighbouring table.
        guard !cuts.isEmpty else { return .boundary }
        guard line.rangeOfCharacter(from: .newlines) == nil else { return .malformed }
        var fields = [Field]()
        func add(_ raw: Substring) -> Bool {
            guard fields.count < Policy.maxColumns else { return false }
            var cell = raw.drop(while: ChecklistSyntax.spaces.contains)
            while let tail = cell.last, ChecklistSyntax.spaces.contains(tail) { cell.removeLast() }
            let value = decode(cell)
            guard Policy.accepts(value) else { return false }
            let range = NSRange(cell.startIndex..<cell.endIndex, in: line)
            fields.append(Field(range: range, value: value))
            return true
        }

        var start = body.startIndex
        for cut in cuts {
            if cut != body.startIndex, !add(body[start..<cut]) { return .malformed }
            start = body.index(after: cut)
        }
        if start < body.endIndex, !add(body[start...]) { return .malformed }
        return fields.isEmpty ? .malformed : .cells(fields)
    }

    private static func alignment(_ value: String) -> Alignment? {
        var marker = value[...]
        let left = marker.first == Policy.colon
        if left { marker.removeFirst() }
        let right = marker.last == Policy.colon
        if right { marker.removeLast() }
        guard marker.count >= Policy.minDashes, marker.allSatisfy({ $0 == Policy.dash }) else { return nil }
        if left { return right ? .center : .left }
        return right ? .right : .natural
    }

    /// Hold just the last possible header until the separator establishes a
    /// table. A malformed data row rejects the entire consecutive table, never
    /// just its tail. Skip further rows until a genuine block boundary.
    private struct Scan {
        private let limit: Int
        var tables = [MarkdownTable]()
        private var rows = [[String]](), ranges = [NSRange](), alignments = [Alignment]()
        private var rejected = false

        init(limit: Int) { self.limit = limit }

        mutating func consume(_ record: Record, at range: NSRange) {
            if case .boundary = record { finish(); return }
            guard !rejected else { return }
            guard case .cells(let fields) = record else {
                if !alignments.isEmpty { rejected = true }
                rows.removeAll()
                ranges.removeAll()
                return
            }
            let values = fields.map(\.value)
            if alignments.isEmpty {
                let markers = values.compactMap(MarkdownTable.alignment)
                if markers.count == values.count, let header = rows.first {
                    guard header.count == markers.count else { rejected = true; return }
                    alignments = markers
                    ranges.append(range)
                } else {
                    rows = [values]
                    ranges = [range]
                }
                return
            }
            guard fields.count == alignments.count, rows.count < limit else {
                rejected = true
                return
            }
            rows.append(values)
            ranges.append(range)
        }

        mutating func finish() {
            if !rejected, !alignments.isEmpty, let first = ranges.first, let last = ranges.last {
                let range = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
                tables.append(MarkdownTable(range: range, lineRanges: ranges, rows: rows, alignments: alignments))
            }
            rows = []
            ranges = []
            alignments = []
            rejected = false
        }
    }
}
