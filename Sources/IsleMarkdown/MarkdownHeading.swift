import IsleCore

/// ATX headings shared by the reader, checklist index, table scanner and live parser.
package enum MarkdownHeading {
    package static let headingPrefix: Character = "#"
    package static let maxHeadingDepth = 6

    package static func parse(_ line: String) -> (text: String, depth: Int)? {
        let markers = line.prefix { $0 == headingPrefix }
        guard !markers.isEmpty, markers.count <= maxHeadingDepth,
              line[markers.endIndex...].first?.isWhitespace == true else { return nil }
        let value = String(line[markers.endIndex...]).clean
        return value.isEmpty ? nil : (value, markers.count)
    }
}
