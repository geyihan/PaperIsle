import Foundation
import IsleCore

/// Builds the same plain Markdown for the pasteboard and the save panel.
/// Only the generated link may navigate to another document.
enum ClippingMarkdown {
    enum Format {
        static let collection = "# 阅读摘录"
        static let title = "# "
        static let section = "## "
        static let numberSuffix = ". "
        static let separator = " · "
        static let documentLink = "[在纸屿中打开]"
        static let quote = MarkdownFormat.quote.rawValue
        static let note = "**批注**　"
        static let newline = "\n"
        static let paragraph = "\n\n"
        static let hardBreak = "  "
        static let lineBreak = hardBreak + newline
        static let backslash: Unicode.Scalar = "\\"
        static let websiteDot = "&#46;"
        static let escapes = CharacterSet(charactersIn: "\\\u{60}*_[]()~|#:@$")
        static let entities: [Unicode.Scalar: String] = ["&": "&amp;", "<": "&lt;", ">": "&gt;"]
        static let bareWebsite = #"(?i)\b(www)\."#
        static let websiteReplacement = "$1" + websiteDot
        static let blockMarkers = CharacterSet(charactersIn: "-+=.)")
        static let blockPrefix = CharacterSet.decimalDigits.union(.whitespaces)
    }

    /// Only canonical local note addresses are actionable. The reader never opens arbitrary destinations.
    static func reference(in paragraph: String) -> (title: String, key: EntryKey)? {
        guard let item = sourceReference(in: paragraph) else { return nil }
        return (item.label.clean + "　›", item.key)
    }

    static func sourceReference(in paragraph: String) -> (label: String, key: EntryKey)? {
        let marker = Format.separator + Format.documentLink + "("
        guard !paragraph.contains(Format.newline), paragraph.hasSuffix(")"),
              let split = paragraph.range(of: marker, options: .backwards) else { return nil }
        let raw = String(paragraph[split.upperBound...].dropLast())
        guard let url = URL(string: raw), let key = Desktop.destination(url), key.link == raw else { return nil }
        let label = String(paragraph[..<split.lowerBound])
        guard !label.clean.isEmpty else { return nil }
        return (label, key)
    }

    /// The native note already has its own title.
    static func removingHeading(_ text: String) -> String {
        guard text.hasPrefix(Format.title), let split = text.range(of: Format.paragraph) else { return text }
        return String(text[split.upperBound...])
    }

    static func render(_ items: [Clipping], includeNotes: Bool) throws -> String {
        guard !items.isEmpty, items.count <= ClippingPolicy.maxItems else {
            throw Problem("请选择 1 至 \(ClippingPolicy.maxItems) 条摘录。")
        }
        var seen = Set<UUID>()
        let multiple = items.count > 1
        var document = multiple ? Format.collection : ""
        for (index, item) in items.enumerated() {
            try item.validate()
            guard seen.insert(item.id).inserted else { throw Problem("导出列表包含重复摘录。") }
            let heading = multiple ? Format.section + String(index + 1) + Format.numberSuffix : Format.title
            var blocks = [heading + literal(item.documentTitle), attribution(item),
                          lines(item.quote, prefix: Format.quote)]
            if includeNotes, !item.note.clean.isEmpty {
                blocks.append(Format.note + lines(item.note, prefix: ""))
            }
            let section = blocks.joined(separator: Format.paragraph)
            let divider = document.isEmpty ? "" : Format.paragraph
            guard document.utf8.count + divider.utf8.count + section.utf8.count + Format.newline.utf8.count
                    <= ClippingPolicy.maxFileBytes else {
                throw Problem("导出内容超过容量上限，请分批导出。")
            }
            document += divider + section
        }
        return document + Format.newline
    }

    static func attribution(_ item: Clipping) -> String {
        let filename = item.sourceName.map {
            ($0.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        }
        var labels = [item.libraryName, filename, item.locator].compactMap { $0 }.map(field)
        labels.append("\(Format.documentLink)(\(item.key.link))")
        return labels.joined(separator: Format.separator)
    }

    // Encode the separator only in fields. Plain quoted text keeps its old grammar.
    static let middleDot = "·", encodedDot = "&#183;"
    static func field(_ value: String) -> String {
        let escaped = literal(value)
        return value.contains(Format.separator)
            ? escaped.replacingOccurrences(of: middleDot, with: encodedDot) : escaped
    }

    /// Decode just the writer's literal grammar. Re-encoding must reproduce
    /// every byte, including entity escapes and the leading Markdown marker.
    static func decodedLiteral(_ value: String) -> String? {
        var plain = ""
        var escaping = false
        for scalar in value.unicodeScalars {
            if scalar == Format.backslash && !escaping {
                escaping = true
            } else {
                plain.unicodeScalars.append(scalar)
                escaping = false
            }
        }
        guard !escaping else { return nil }
        if plain.contains("&") {
            plain = plain.replacingOccurrences(of: Format.websiteDot, with: ".")
            // Decode ampersands last. A literal "&lt;" is written "&amp;lt;".
            for (character, entity) in Format.entities where character != "&" {
                plain = plain.replacingOccurrences(of: entity, with: String(character))
            }
            if let ampersand = Format.entities["&"] {
                plain = plain.replacingOccurrences(of: ampersand, with: "&")
            }
        }
        guard literal(plain).utf8.elementsEqual(value.utf8) else { return nil }
        return plain
    }

    static func lines(_ value: String, prefix: String) -> String {
        value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { prefix + literal(String($0)) }
            .joined(separator: Format.lineBreak)
    }

    static func literal(_ value: String) -> String {
        var escaped = ""
        var atPrefix = true
        for scalar in value.unicodeScalars {
            if CharacterSet.newlines.contains(scalar) {
                escaped.append(" ")
            } else if let entity = Format.entities[scalar] {
                escaped.append(entity)
            } else {
                if Format.escapes.contains(scalar) || (atPrefix && Format.blockMarkers.contains(scalar)) {
                    escaped.append("\\")
                }
                escaped.unicodeScalars.append(scalar)
            }
            atPrefix = atPrefix && Format.blockPrefix.contains(scalar)
        }
        // A bare www link needs no Markdown punctuation to become clickable in GFM.
        guard escaped.contains(".") else { return escaped }
        return escaped.replacingOccurrences(of: Format.bareWebsite, with: Format.websiteReplacement,
                                            options: .regularExpression)
    }
}
