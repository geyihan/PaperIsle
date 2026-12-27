import Foundation

/// PDF extraction omits empty pages. The original one-based page label,
/// not the position in the extracted array, is the physical page number.
package enum PDFPageLabel {
    package static let first = 1
    private static let prefix = "第 "
    private static let suffix = " 页"
    private static let maximumBytes = format(Policy.maxPages).utf8.count

    package static func format(_ number: Int) -> String {
        prefix + String(number) + suffix
    }

    package static func number(_ label: String) -> Int? {
        guard label.utf8.count <= maximumBytes, label.hasPrefix(prefix), label.hasSuffix(suffix),
              let value = Int(label.dropFirst(prefix.count).dropLast(suffix.count)),
              (first...Policy.maxPages).contains(value), label == format(value) else { return nil }
        return value
    }
}
