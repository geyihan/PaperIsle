import Foundation
import IsleCore

struct MaterialExcerpt: Equatable, Sendable {
    static let contextRadius = 28
    static let maxTermLength = Policy.maxQuery
    static let ellipsis = "…"

    let text: String
    let hit: NSRange

    static func find(_ term: String, in text: String) -> MaterialExcerpt? {
        let normalizedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTerm.isEmpty,
              normalizedTerm.count <= maxTermLength,
              normalizedTerm.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.isEmpty,
              let rawMatchRange = text.range(of: normalizedTerm, options: [.caseInsensitive])
        else {
            return nil
        }

        let matchRange = text.rangeOfComposedCharacterSequences(for: rawMatchRange)
        let windowStart = text.index(
            matchRange.lowerBound,
            offsetBy: -contextRadius,
            limitedBy: text.startIndex
        ) ?? text.startIndex
        let windowEnd = text.index(
            matchRange.upperBound,
            offsetBy: contextRadius,
            limitedBy: text.endIndex
        ) ?? text.endIndex

        let hasLeadingEllipsis = windowStart > text.startIndex
        let hasTrailingEllipsis = windowEnd < text.endIndex
        let snippet = text[windowStart..<windowEnd]

        var excerptText = ""
        excerptText.reserveCapacity(
            snippet.utf8.count
                + (hasLeadingEllipsis ? ellipsis.utf8.count : 0)
                + (hasTrailingEllipsis ? ellipsis.utf8.count : 0)
        )
        if hasLeadingEllipsis {
            excerptText.append(ellipsis)
        }
        excerptText.append(contentsOf: snippet)
        if hasTrailingEllipsis {
            excerptText.append(ellipsis)
        }

        let leadingOffset = hasLeadingEllipsis ? ellipsis.utf16.count : 0
        let prefixUTF16Count = text.utf16.distance(from: windowStart, to: matchRange.lowerBound)
        let matchUTF16Count = text.utf16.distance(from: matchRange.lowerBound, to: matchRange.upperBound)
        let hit = NSRange(location: leadingOffset + prefixUTF16Count, length: matchUTF16Count)

        return MaterialExcerpt(text: excerptText, hit: hit)
    }
}
