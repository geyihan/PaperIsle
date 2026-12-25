import Foundation
import IsleCore

/// Only user-selected files can become companions of an imported Markdown
/// file. Resolving a relative string is a dictionary lookup, never a file read.
package struct MarkdownImageBatch {
    package static func isMarkdown(_ url: URL) -> Bool { Rule.markdown.contains(url.pathExtension.lowercased()) }
    struct Article {
        let text: String
        let pictures: [URL]
    }

    private enum Rule {
        static let markdown = Set([LibraryFormat.markdownExtension, "markdown"])
        static let token = #"^!\[([^\[\]\r\n]*)\]\((.+)\)$"#
        static let delimiters = CharacterSet(charactersIn: "?#")
        static let excluded = CharacterSet(charactersIn: ":\\").union(.controlCharacters)
        static let root = "/"
        static let open = "<", close = ">"
        static let newline = "\n"
        static let changed = Problem("同一份 Markdown 的配图与先前版本不同，请分开导入或更换目标目录。")
        static let ambiguous = Problem("选择的目录中存在重名或重复的资料，请检查后重新导入。")
    }

    private(set) var inputs = [URL: Data]()
    private(set) var articles = [URL: Article]()
    private(set) var consumed = Set<URL>()
    private(set) var bytes = 0

    init(files: [ImportFile], enabled: Bool, read: (URL) throws -> Data) throws {
        guard enabled, files.contains(where: { Rule.markdown.contains($0.url.pathExtension.lowercased()) }),
              files.contains(where: { NoteImage.isImage($0.url.lastPathComponent) }) else { return }
        var digests = [URL: String]()
        var available = [String: URL]()
        for file in files where NoteImage.isImage(file.url.lastPathComponent) {
            let url = file.url
            guard url.isFileURL, available.updateValue(url, forKey: url.standardizedFileURL.path) == nil
            else { throw Rule.ambiguous }
        }
        let regex = try NSRegularExpression(pattern: Rule.token)
        for file in files where Rule.markdown.contains(file.url.pathExtension.lowercased()) {
            try Task.checkCancellation()
            let url = file.url
            let raw = try materialize(file, read: read)
            guard raw.count <= Policy.maxRecord, let text = String(data: raw, encoding: .utf8),
                  text.count <= Policy.maxNote, text.contains("![") else { continue }
            var lines = WikiLinks.lines(in: text)
            var fence: WikiLinks.Fence?
            var paths = [String: String]()
            var sources = [URL]()
            for index in lines.indices {
                let trimmed = lines[index].drop(while: WikiLinks.indentation.contains)
                if let current = fence {
                    if current.ends(at: trimmed) { fence = nil }
                    continue
                }
                if let start = WikiLinks.Fence(trimmed) { fence = start; continue }
                let title = NoteImage.title(width: NoteImage.displayWidth(in: lines[index]))
                let line = lines[index].clean as NSString
                guard let match = regex.firstMatch(in: line as String, range: NSRange(location: .zero, length: line.length)),
                      let target = Self.target(String(line.substring(with: match.range(at: 2)).dropLast(title.count)), from: url),
                      let selected = available[target], let chosen = files.first(where: { $0.url == selected })
                else { continue }
                let data = try materialize(chosen, read: read)
                let digest = digests[selected] ?? LibraryFormat.sha(data)
                digests[selected] = digest
                if paths[digest] == nil {
                    guard sources.count < Policy.maxFiles else { throw NoteImage.tooMany }
                    sources.append(selected)
                    paths[digest] = NoteImage.prefix + digest + "." + selected.pathExtension.lowercased()
                }
                guard let path = paths[digest] else { throw NoteImage.invalid }
                let alt = line.substring(with: match.range(at: 1))
                lines[index] = "![\(alt)](\(path)\(title))"
                consumed.insert(selected)
            }
            if !sources.isEmpty {
                let body = lines.joined(separator: Rule.newline)
                try LibraryFormat.checkBody(body, hasSources: true)
                articles[url] = Article(text: body, pictures: sources)
            }
        }
    }

    private static func target(_ raw: String, from url: URL) -> String? {
        let value = raw.hasPrefix(Rule.open) && raw.hasSuffix(Rule.close) ? String(raw.dropFirst().dropLast()) : raw
        guard value.rangeOfCharacter(from: Rule.delimiters) == nil,
              let decoded = value.removingPercentEncoding, !decoded.isEmpty, !decoded.hasPrefix(Rule.root),
              decoded.rangeOfCharacter(from: Rule.excluded) == nil, NoteImage.isImage(decoded) else { return nil }
        return url.deletingLastPathComponent().appending(path: decoded).standardizedFileURL.path
    }

    private mutating func materialize(_ file: ImportFile, read: (URL) throws -> Data) throws -> Data {
        if let existing = inputs[file.url] { return existing }
        let data = try read(file.url)
        bytes += data.count
        guard bytes <= Policy.maxBatchBytes else { throw LibraryStore.batchTooLarge }
        if let digest = file.expectedDigest, LibraryFormat.sha(data) != digest { throw LibraryFormat.changed }
        inputs[file.url] = data
        return data
    }

    func checkDuplicate(_ url: URL, against docs: [Document], target: UUID?, digest: String) throws {
        guard let article = articles[url] else { return }
        let expected = Set(article.pictures.compactMap { inputs[$0].map(LibraryFormat.sha) })
        guard docs.contains(where: { doc in
            doc.folderID == target && doc.body == article.text && doc.sources.contains { $0.digest == digest } &&
                expected.isSubset(of: Set(doc.sources.map(\.digest)))
        }) else { throw Rule.changed }
    }
}
