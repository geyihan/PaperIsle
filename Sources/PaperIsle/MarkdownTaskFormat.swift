import Foundation
import IsleCore

extension MarkdownFormat {
    /// Only insert missing markers. A mixed selection never unchecks completed tasks.
    func taskEdit(_ text: String, _ selected: NSRange) throws -> MarkdownEdit {
        try MarkdownPolicy.check(selected, in: text)
        let tableLines = try Self.tableLineStarts(in: text)
        let body = text as NSString
        let coverage = body.lineRange(for: selected)
        var lower = selected.location, upper = NSMaxRange(selected)
        var fence: ChecklistParser.Fence?
        var start = 0, output = ""

        // Start at the beginning to recognize selections wholly inside a code block.
        while true {
            var end = start, contents = start
            body.getLineStart(nil, end: &end, contentsEnd: &contents, for: NSRange(location: start, length: 0))
            let row = body.substring(with: NSRange(location: start, length: contents - start))
            let line = row.drop(while: ChecklistSyntax.spaces.contains)
            let protected: Bool
            if let active = fence {
                if active.ends(at: line) { fence = nil }
                protected = true
            } else {
                fence = ChecklistParser.Fence(line)
                protected = fence != nil
            }
            if start >= coverage.location {
                let ending = body.substring(with: NSRange(location: contents, length: end - contents))
                if !protected, !tableLines.contains(start), selected.length == 0 || !row.clean.isEmpty,
                   let (position, marker) = insertion(in: line) {
                    let head = row[..<position]
                    let at = start + head.utf16.count
                    if selected.location >= at { lower += marker.utf16.count }
                    if NSMaxRange(selected) >= at { upper += marker.utf16.count }
                    output += head
                    output += marker
                    output += row[position...]
                    output += ending
                } else {
                    output += row + ending
                }
            }
            if start >= coverage.location, end >= NSMaxRange(coverage) { break }
            guard end > start else { throw MarkdownPolicy.stale }
            start = end
        }
        return MarkdownEdit(range: coverage, replacement: output,
                            selection: NSRange(location: lower, length: upper - lower))
    }

    private func insertion(in line: Substring) -> (String.Index, String)? {
        typealias Syntax = ChecklistSyntax
        if line.first == ReadingPolicy.headingPrefix, Paragraph.heading(String(line)) != nil { return nil }
        guard let bullet = line.first, Syntax.bullets.contains(bullet),
              let space = line.dropFirst().first, Syntax.spaces.contains(space)
        else { return (line.startIndex, Self.task.rawValue) }
        let rest = line.dropFirst().drop(while: Syntax.spaces.contains)
        if Syntax.marker(in: rest) != nil { return nil }
        return (rest.startIndex, String(Self.task.rawValue.dropFirst(Self.list.rawValue.count)))
    }
}
