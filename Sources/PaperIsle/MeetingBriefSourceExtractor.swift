import Foundation
import IsleCore
import OSLog

struct MeetingBriefDecision: Equatable, Sendable {
    let line: Int
    let text: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

/// Extract literal, individually attributable lines from a verified note.
/// The caller owns the document identity and revision associated with these positions.
enum MeetingBriefSourceExtractor {
    private enum Rule {
        static let firstLine = 1, codeIndent = 4
        static let maxDecisions = MeetingActionPolicy.limit, maxText = MeetingPolicy.fieldLimit
        static let excess = Problem("单篇纪要的会议结论超过 \(maxDecisions) 条，无法完整生成简报。")
        static let commentStart = "<!--", commentEnd = "-->"
        static let decoration = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespacesAndNewlines)
        static let placeholders: Set<String> = [
            "无", "暂无", "无结论", "暂无结论", "尚无结论", "待定", "待补充", "待填写", "待确认", "tbd", "todo", "n/a"
        ]
    }

    static func decisions(in body: String) throws -> [MeetingBriefDecision] {
        try Task.checkCancellation()
        try MarkdownPolicy.validate(body)
        guard let section = Paragraph.heading(MeetingNotePolicy.result) else { throw MeetingNotePolicy.unavailable }
        guard body.contains(section.text) else { return [] }
        let markdown = try LiveMarkdown(body)
        let source = body as NSString
        var result = [MeetingBriefDecision]()
        var active = false, inComment = false
        // The editor limits interactive grids. Longer output tables still
        // contain cells, never individual meeting decisions.
        var tables = try MarkdownTable.parse(body, forOutput: true)[...]
        for (index, row) in markdown.lines.enumerated() {
            try Task.checkCancellation()
            let start = row.range.location
            while let table = tables.first, NSMaxRange(table.range) <= start { tables = tables.dropFirst() }
            guard row.block != .code, row.block != .fence else { continue }
            let raw = source.substring(with: row.range)
            let indent = raw.prefix(while: ChecklistSyntax.spaces.contains)
            let indented = indent.count >= Rule.codeIndent || indent.contains { $0 != MarkdownTablePolicy.space }
            guard !indented || inComment else { continue }
            let hidden = inComment
            let commented = containsComment(in: row, source: source, open: &inComment)
            guard !hidden else { continue }
            if let table = tables.first, NSLocationInRange(start, table.range) { continue }
            switch row.block {
            case .heading(let level):
                // Every heading closes the previous section, including a subheading.
                active = !commented && level == section.depth && row.prefix?.location == start &&
                    Paragraph.heading(raw)?.text == section.text
            case .body, .bullet, .ordered:
                guard active, !commented, !row.spans.contains(where: { $0.style == .strike }) else { continue }
                let content = row.prefix.map { NSMaxRange($0) } ?? start
                let text = source.substring(with: NSRange(content..<NSMaxRange(row.range))).clean
                guard !text.isEmpty, text.first != MarkdownTablePolicy.quote,
                      !text.contains(MarkdownFormat.code.rawValue), ChecklistSyntax.marker(in: text[...]) == nil
                else { continue }
                let token = text.trimmingCharacters(in: Rule.decoration)
                guard !token.isEmpty, !Rule.placeholders.contains(token.lowercased()) else { continue }
                guard result.count < Rule.maxDecisions else { throw Rule.excess }
                try PlanPolicy.checkInput(text, section.text, limit: Rule.maxText)
                result.append(MeetingBriefDecision(line: index + Rule.firstLine, text: text))
            case .quote, .task, .rule, .fence, .code:
                continue
            }
        }
        try Task.checkCancellation()
        MeetingPolicy.log.debug("Extracted meeting decisions, count \(result.count)")
        return result
    }

    private static func containsComment(in row: LiveMarkdown.Line, source: NSString, open: inout Bool) -> Bool {
        var found = open, start = row.range.location, spans = row.spans[...]
        let end = NSMaxRange(row.range)
        while start < end {
            let marker = source.range(of: open ? Rule.commentEnd : Rule.commentStart, options: .literal,
                                      range: NSRange(start..<end))
            guard marker.location != NSNotFound else { break }
            start = NSMaxRange(marker)
            // A literal example cannot start a comment. Once a real comment
            // starts, backticks inside it cannot conceal its closing marker.
            if !open {
                while let span = spans.first, span.style != .code || NSMaxRange(span.range) <= marker.location {
                    spans = spans.dropFirst()
                }
                if let code = spans.first, NSLocationInRange(marker.location, code.range) { continue }
            }
            found = true
            open.toggle()
        }
        return found
    }
}
