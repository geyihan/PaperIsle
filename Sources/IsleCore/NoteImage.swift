import Foundation

/// A pasted image is never a borrowed URL. The normal source store owns its
/// immutable bytes and moves them with the document on export and restore.
package struct NoteImage: Equatable, Codable, Sendable {
    package static let label = "图片"
    package static let png = "png"
    package static let tiff = "tiff"
    package static let jpeg = "jpg"
    package static let missing = Problem("正文图片缺少原件。请从原文复制图片后重新粘贴，或删除失效的图片链接。")
    package static let invalid = Problem("图片无效、已变化或超过容量限制，未插入。")
    package static let inUse = Problem("正文仍在使用这张图片。请先删除对应的 Markdown 图片链接。")
    package static let tooMany = Problem("图片和其他资料合计最多 \(Policy.maxFiles) 份，请减少后重试。")
    package static let prefix = "../" + Policy.originals + "/"
    package let bytes: Data
    package let name: String
    package let digest: String
    private static func path(name: String, digest: String) -> String {
        prefix + digest + "." + (name as NSString).pathExtension.lowercased()
    }
    package var path: String { Self.path(name: name, digest: digest) }
    package var markdown: String { "![\(Self.label)](\(path))" }

    package init(bytes: Data, name: String) throws {
        guard !bytes.isEmpty, bytes.count <= Policy.maxBytes else { throw Self.invalid }
        self.name = name
        self.bytes = bytes
        digest = LibraryFormat.sha(bytes)
        try validate()
    }

    package func validate() throws {
        guard Self.isImage(name), !bytes.isEmpty, bytes.count <= Policy.maxBytes,
              digest == LibraryFormat.sha(bytes) else { throw Self.invalid }
        try LibraryFormat.validateName(name, file: true)
        _ = try AttachmentFormat.segments(bytes, ext: (name as NSString).pathExtension)
    }

    package static func isImage(_ name: String) -> Bool {
        AttachmentFormat.kind(ext: (name as NSString).pathExtension) == .image
    }

    package static func path(for source: Source) -> String? {
        guard isImage(source.name), LibraryFormat.validDigest(source.digest) else { return nil }
        return path(name: source.name, digest: source.digest)
    }

    package static func used(_ path: String, in body: String) -> Bool {
        body.contains("](" + path + ")") || body.contains("](" + path + widthTitle)
    }

    // A Markdown title keeps the destination portable. Only our exact title
    // syntax has layout semantics. Never treat arbitrary HTML as a size.
    package static let widthRange = 32...1_440
    private static let widthTitle = " \"width="
    private static let quote = "\""

    package static func displayWidth(in line: String) -> Int? {
        let raw = line.clean
        guard raw.hasPrefix("!["), raw.hasSuffix(quote + ")"),
              !raw.contains(where: \.isNewline), let target = raw.range(of: "]("),
              let marker = raw.range(of: widthTitle, options: .backwards), marker.lowerBound > target.upperBound
        else { return nil }
        let digits = raw[marker.upperBound...].dropLast((quote + ")").count)
        guard let number = Int(digits), widthRange.contains(number), String(number) == digits else { return nil }
        return number
    }

    package static func title(width: Int?) -> String {
        guard let width, widthRange.contains(width) else { return "" }
        return widthTitle + String(width) + quote
    }

    package static func resizing(_ line: String, to width: Int?) throws -> String {
        guard !line.contains(where: \.isNewline), width.map(widthRange.contains) ?? true,
              destination(line) != nil, let close = line.lastIndex(of: ")") else { throw invalid }
        let old = title(width: displayWidth(in: line))
        return String(line[..<close].dropLast(old.count)) + title(width: width) + line[close...]
    }

    package static func referenced(in text: String) -> Set<String> {
        guard text.contains(prefix) else { return [] }
        var paths = Set<String>()
        var fence: WikiLinks.Fence?
        for line in WikiLinks.lines(in: text) {
            let stripped = line.drop(while: WikiLinks.indentation.contains)
            if let current = fence {
                if current.ends(at: stripped) { fence = nil }
            } else if let start = WikiLinks.Fence(stripped) { fence = start }
            else if let path = destination(line) { paths.insert(path) }
        }
        return paths
    }

    package static func rewriting(_ text: String, replacement: (String) throws -> String?) throws -> String {
        guard text.contains(prefix) else { return text }
        return try rewriting(text, matches: nil, replacement: replacement)
    }

    package static func rewriting(_ text: String, matches: ((String) -> Bool)?,
                                  replacement: (String) throws -> String?) throws -> String {
        let raw = text as NSString
        var fence: WikiLinks.Fence?
        var output = ""
        var offset = 0
        while offset < raw.length {
            try Task.checkCancellation()
            var end = offset, content = offset
            raw.getLineStart(nil, end: &end, contentsEnd: &content, for: NSRange(location: offset, length: .zero))
            let line = raw.substring(with: NSRange(location: offset, length: content - offset))
            let trimmed = line.drop(while: WikiLinks.indentation.contains)
            var rendered = line
            if let reading = fence {
                if reading.ends(at: trimmed) { fence = nil }
            } else if let start = WikiLinks.Fence(trimmed) {
                fence = start
            } else if let path = destination(line, matches: matches), let value = try replacement(path),
                      let range = line.range(of: path, options: [.backwards, .literal]) {
                rendered.replaceSubrange(range, with: value)
            }
            output += rendered
            output += raw.substring(with: NSRange(location: content, length: end - content))
            offset = end
        }
        return output
    }

    package static func requireSources(in doc: Document) throws {
        guard referenced(in: doc.body).isSubset(of: Set(doc.sources.compactMap(path(for:)))) else { throw missing }
    }

    /// Only render full-line images whose target is owned by the current
    /// article. Other Markdown stays editable, with no filesystem/network probe.
    package static func destination(_ line: String, matches: ((String) -> Bool)? = nil) -> String? {
        let raw = line.clean
        guard raw.hasPrefix("!["), raw.hasSuffix(")"), let offset = raw.range(of: "]("),
              !raw.contains(where: \.isNewline) else { return nil }
        let path = String(raw[offset.upperBound...].dropLast(1 + title(width: displayWidth(in: raw)).count))
        if let matches { return matches(path) ? path : nil }
        guard path.hasPrefix(prefix), !path.dropFirst(prefix.count).contains("/"),
              isImage(path), LibraryFormat.validDigest((String(path.dropFirst(prefix.count)) as NSString).deletingPathExtension)
        else { return nil }
        return path
    }
}
