import Foundation
import IsleCore
import OSLog

/// The preview and the saved body use the same insertion, including its separator.
struct FocusAppendPatch: Sendable {
    private enum Rule {
        static let firstLine = 1
        static let paragraphBreaks = PlanReport.Format.paragraph.count
        static let carriageReturn = "\r"
        static let prepared = "Prepared focus append preview"
    }

    static let duplicate: Problem = FocusSendGuard.duplicate
    let body: String
    let insertion: String
    let separator: String
    /// One-based line at the start of the selected text, after the separator.
    let line: Int

    init(original: String, text: String) throws {
        try MarkdownPolicy.validate(original)
        try FocusSendGuard.check(text, in: original)

        // Swift treats CRLF as one Character. Match the nearest line ending and
        // supply only missing breaks, preserving both inputs byte for byte.
        let gap = original.isEmpty ? .zero : Rule.paragraphBreaks
        let trailing = original.suffix(gap).reversed().prefix(while: \.isNewline).count
        let missing = gap - trailing
        let ending = original.last(where: \.isNewline).map { String($0) } ?? PlanReport.Format.newline
        var spacing = String(repeating: ending, count: missing)
        // Complete a final CR before a leading LF so the selection starts at
        // a character boundary. The extra byte completes the same line break.
        if ending == Rule.carriageReturn && text.hasPrefix(PlanReport.Format.newline) {
            spacing += PlanReport.Format.newline
        }
        separator = spacing
        insertion = separator + text
        body = original + insertion
        try MarkdownPolicy.validate(body)
        line = Rule.firstLine + original.lazy.filter(\.isNewline).count + missing
        PlanArchivePolicy.log.debug("\(Rule.prepared, privacy: .public)")
    }
}
