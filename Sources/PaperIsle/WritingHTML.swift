import Foundation
import ImageIO
import IsleCore
import UniformTypeIdentifiers

private enum HTMLLayout {
    static let head = """
    <!doctype html>
    <html lang="zh-CN"><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
    body{margin:3rem auto;padding:0 5%;max-width:48rem;color:#20242a;font:1rem/1.72 -apple-system,system-ui,sans-serif;overflow-wrap:anywhere}
    h1,h2,h3,h4,h5,h6{line-height:1.35;break-after:avoid}
    p,blockquote,td,th,pre{white-space:pre-wrap}
    pre,code{font-family:ui-monospace,monospace;tab-size:4;background:#f4f6f8}
    pre{padding:1em;border-radius:.4em;overflow-wrap:anywhere}
    blockquote{margin:1em 0;border-left:.25em solid #87a5ca;padding-left:1em}
    table{border-collapse:collapse;width:100%;table-layout:fixed}
    th,td{padding:.4em;border:1px solid #ccd2d9;vertical-align:top;text-align:left}
    th{background:#f4f6f8} .right{text-align:right} .center{text-align:center}
    img{display:block;height:auto;max-width:100%;margin:1em auto;break-inside:avoid}
    @media print{body{padding:0;margin:0;max-width:none}img{max-height:88vh;object-fit:contain}tr{break-inside:avoid}thead{display:table-header-group}}
    </style>
    """
    static let end = "</body></html>"
    static let dataURI = "data:image/png;base64,"
    static let header = "th", cell = "td"

    static func imageData(_ image: CGImage) throws -> String {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw NoteImage.invalid }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw NoteImage.invalid }
        return dataURI + data.base64EncodedString()
    }

    static func table(_ table: MarkdownTable) -> String {
        var result = "<table><thead>"
        for (index, row) in table.rows.enumerated() {
            let element = index == .zero ? header : cell
            result += "<tr>"
            for (value, alignment) in zip(row, table.alignments) {
                result += "<\(element) class=\"\(alignment.rawValue)\">\(HTMLText.inline(value))</\(element)>"
            }
            result += "</tr>"
            if index == .zero { result += "</thead><tbody>" }
        }
        return result + "</tbody></table>"
    }
}

extension WritingOutput {
    func html() throws -> Data {
        let name = HTMLText.escaped(title)
        var data = Data(HTMLLayout.head.utf8)
        func append(_ fragment: String) throws {
            guard fragment.utf8.count <= Policy.maxBatchBytes - data.count else { throw WritingOutputPolicy.limit }
            data.append(contentsOf: fragment.utf8)
        }
        try append("<title>\(name)</title></head><body><h1>\(name)</h1>")
        var cache = [String: String]()
        for block in blocks {
            try Task.checkCancellation()
            if let table = block.table {
                try append(HTMLLayout.table(table))
            } else if let p = block.paragraph {
                if let path = Self.picture(block), let image = images[path] {
                    let width = NoteImage.displayWidth(in: p.text).map { " width=\"\($0)\"" } ?? ""
                    if cache[path] == nil { cache[path] = try HTMLLayout.imageData(image) }
                    guard let encoded = cache[path] else { throw NoteImage.invalid }
                    try append("<img\(width) alt=\"\(NoteImage.label)\" src=\"")
                    try append(encoded)
                    try append("\">")
                } else if p.role == .code {
                    try append("<pre><code>\(HTMLText.escaped(p.text))</code></pre>")
                } else if p.role == .heading {
                    let tag = "h\(min(p.level + 1, ReadingPolicy.maxHeadingDepth))"
                    try append("<\(tag)>\(HTMLText.inline(p.text))</\(tag)>")
                } else if let quote = p.blockQuote {
                    try append("<blockquote>\(HTMLText.inline(quote.text))</blockquote>")
                } else if LiveMarkdown.isRule(p.text[...]) {
                    try append("<hr>")
                } else {
                    try append("<p>\(HTMLText.inline(p.text))</p>")
                }
            }
        }
        try append(HTMLLayout.end)
        return data
    }
}
