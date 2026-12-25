import Foundation

/// Both output formats use the live editor's UTF-16 spans. Only markup chosen
/// below is emitted. Keep destination text visible and never create active URLs.
enum HTMLText {
    static func escaped(_ raw: String) -> String {
        var result = ""
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func runs(_ raw: String, append: (String, LiveMarkdown.Style?) -> Void) {
        guard let projection = try? LiveMarkdown(raw) else { append(raw, nil); return }
        let text = raw as NSString
        var cursor = Int.zero
        for line in projection.lines {
            for span in line.spans where span.range.location >= cursor {
                guard NSMaxRange(span.range) <= text.length, span.style != .link else { continue }
                if cursor < span.range.location {
                    append(text.substring(with: NSRange(location: cursor, length: span.range.location - cursor)), nil)
                }
                let value = text.substring(with: span.content)
                if span.style == .formula {
                    append(FormulaText.render(value) ?? text.substring(with: span.range), .formula)
                } else { append(value, span.style) }
                cursor = NSMaxRange(span.range)
            }
        }
        if cursor < text.length { append(text.substring(from: cursor), nil) }
    }

    static func inline(_ raw: String) -> String {
        var result = ""
        runs(raw) { value, style in
            let tag: String
            switch style {
            case .bold: tag = "strong"
            case .italic: tag = "em"
            case .highlight: tag = "mark"
            case .strike: tag = "del"
            case .code: tag = "code"
            case .formula: tag = "var"
            case .link, nil: result += escaped(value); return
            }
            result += "<\(tag)>\(escaped(value))</\(tag)>"
        }
        return result
    }
}
