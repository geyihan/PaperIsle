import Foundation
import IsleCore

package enum ChecklistSyntax {
    package static let bullets: Set<Character> = ["-", "*", "+"]
    package static let spaces = WikiLinks.indentation
    package static let opening: Character = "["
    package static let closing: Character = "]"
    package static let pending = " "
    package static let complete = "x"
    package static let checked = [complete, "X"]
    package static let stale = Problem("清单位置或正文已变化，无法更新这一项。")

    /// The editor also recognizes an empty box as a valid prefix. The index
    /// requires a nonempty label before a row is actionable.
    package static func marker(in box: Substring) -> Substring? {
        guard box.first == opening else { return nil }
        let content = box.dropFirst()
        guard let token = content.first,
              String(token) == pending || checked.contains(String(token)) else { return nil }
        let bracket = content.dropFirst()
        guard bracket.first == closing, bracket.dropFirst().first.map(spaces.contains) ?? true else { return nil }
        return content
    }
}

package struct ChecklistItem: Sendable {
    package let lineNumber: Int
    package let text: String
    package let heading: String?
    package let checked: Bool
    package let markerRange: NSRange
    // Retain the original Swift string by value. Equal labels and equivalent Unicode
    // spellings must never redirect a write to a different source line.
    fileprivate let source: String

    package func toggled(in body: String) throws -> String {
        guard body.utf8.count <= Policy.maxRecord, source.utf8.elementsEqual(body.utf8) else {
            throw ChecklistSyntax.stale
        }
        try MarkdownPolicy.check(markerRange, in: body)
        let original = body as NSString
        let marker = original.substring(with: markerRange)
        guard checked ? ChecklistSyntax.checked.contains(marker) : marker == ChecklistSyntax.pending else {
            throw ChecklistSyntax.stale
        }
        let replacement = checked ? ChecklistSyntax.pending : ChecklistSyntax.complete
        return original.replacingCharacters(in: markerRange, with: replacement)
    }
}

package enum ChecklistParser {
    private typealias Syntax = ChecklistSyntax

    package typealias Fence = WikiLinks.Fence

    package static func tasks(in body: String) throws -> [ChecklistItem] {
        try MarkdownPolicy.validate(body)
        guard body.contains(Syntax.opening) else { return [] }
        var result: [ChecklistItem] = []
        var heading: String?
        var fence: Fence?
        let source = body as NSString
        var offset = 0, lineNumber = 0
        while offset < source.length {
            var end = offset, contents = offset
            source.getLineStart(nil, end: &end, contentsEnd: &contents, for: NSRange(location: offset, length: 0))
            guard end > offset else { throw Syntax.stale }
            let row = source.substring(with: NSRange(location: offset, length: contents - offset))
            let line = row.drop(while: Syntax.spaces.contains)
            lineNumber += 1
            defer { offset = end }
            if let active = fence {
                if active.ends(at: line) { fence = nil }
                continue
            }
            if let delimiter = Fence(line) {
                fence = delimiter
                continue
            }
            if line.first == MarkdownHeading.headingPrefix, let section = MarkdownHeading.parse(String(line)) {
                heading = section.text
                continue
            }
            guard let bullet = line.first, Syntax.bullets.contains(bullet) else { continue }
            let tail = line.dropFirst()
            guard let gap = tail.first, Syntax.spaces.contains(gap) else { continue }
            guard let content = Syntax.marker(in: tail.drop(while: Syntax.spaces.contains)),
                  let mark = content.first else { continue }
            let done = Syntax.checked.contains(String(mark))
            let rest = content.dropFirst().dropFirst()
            let label = String(rest).clean
            guard !label.isEmpty else { continue }
            let location = offset + row[..<content.startIndex].utf16.count
            result.append(ChecklistItem(lineNumber: lineNumber, text: label, heading: heading,
                                        checked: done, markerRange: NSRange(location: location, length: mark.utf16.count),
                                        source: body))
        }
        return result
    }

    /// Only the checkbox character may differ, including when the surrounding
    /// text contains decomposed accents or CRLF line endings.
    package static func isSingleToggle(from before: String, to after: String) -> Bool {
        guard before.utf8.count <= Policy.maxRecord, before.utf8.count == after.utf8.count,
              let items = try? tasks(in: before),
              let difference = zip(before.utf16, after.utf16).enumerated().first(where: { $0.element.0 != $0.element.1 }),
              let item = items.first(where: { $0.markerRange.location == difference.offset }),
              let updated = try? item.toggled(in: before) else { return false }
        return updated.utf8.elementsEqual(after.utf8)
    }
}
