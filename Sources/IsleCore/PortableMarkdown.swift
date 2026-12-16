import Darwin
import Foundation
import OSLog

/// Export the saved article only. A document's catalog of sources may also
/// contain PDFs, an imported Markdown file or images absent from its body.
package struct PortableMarkdown: Sendable {
    private enum Rule {
        static let assets = ".assets", dot = ".", separator = "/"
        static let markdown = dot + LibraryFormat.markdownExtension
        static let stemBytes = Int(NAME_MAX) - markdown.utf8.count
        static let assetStemLimit = Policy.maxFolderName - assets.count
        static let space = " ", escapedSpace = "%20"
        static let substitute = "_", picture = "image-"
        static let first = 1
        static let create = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
        static let fileMode = mode_t(S_IRUSR | S_IWUSR)
        static let directoryMode = mode_t(S_IRWXU)
        static let failed = Problem("无法完整写入 Markdown 和配图，请检查权限、文件名称和可用空间。")
        static let stale = Problem("知识库或文章在导出前已变化。请先刷新，再导出已保存的版本。")
        static let blank = Problem("文章尚无正文。只有附件的文档可以使用「分享文档」。")
        static let tooLarge = Problem("导出后的相对图片路径使正文超过导入上限，请缩短文章标题后重试。")
    }

    package let name: String
    package let markdown: String
    package let assets: String
    private let document: Document
    private let library: Library

    package init(_ document: Document, in library: Library) throws {
        guard !document.body.clean.isEmpty else { throw Rule.blank }
        try LibraryFormat.checkBody(document.body, hasSources: false)
        try LibraryFormat.validateName(document.title)
        guard document.sources.count <= Policy.maxFiles, library.documents.count <= Policy.maxTopics,
              library.documents.first(where: { $0.id == document.id }) == document else { throw Rule.stale }
        // Use the same portable alphabet as the on-disk wiki. In particular,
        // a title can never add a path component, hidden name or package suffix.
        var stem = ""
        for scalar in document.title.precomposedStringWithCanonicalMapping.unicodeScalars {
            let part = LibraryFormat.safeTitle.contains(scalar) ? String(scalar) : Rule.substitute
            guard stem.utf8.count + part.utf8.count <= Rule.stemBytes else { break }
            stem += part
        }
        let name = stem.clean
        guard !name.isEmpty else { throw Rule.failed }
        // Folder import checks every path component before it pairs pictures.
        // Reserve the suffix in that limit without shortening the article title.
        var assetStem = String(name.prefix(Rule.assetStemLimit))
        while assetStem.utf8.count + Rule.assets.utf8.count > Int(NAME_MAX) { assetStem.removeLast() }
        let assets = try Organization.folderName(assetStem.clean + Rule.assets)
        try LibraryFormat.validateName(name + Rule.markdown, file: true)
        self.name = name
        self.markdown = name + Rule.markdown
        self.assets = assets
        self.document = document
        self.library = library
    }

    private struct Picture {
        let name: String
        let source: Source
    }

    /// Only an independent image line can be displayed by the editor and
    /// rebound on import. Keep fences, URLs, whitespace and line endings intact.
    private func contents() throws -> (Data, [Picture]) {
        var owned = [String: Source]()
        for source in document.sources {
            if let path = NoteImage.path(for: source) { owned[path] = source }
        }
        let raw = document.body as NSString
        var pictures = [Picture]()
        var destinations = [String: String]()
        var fence: WikiLinks.Fence?
        var output = ""
        var offset = 0
        let folder = assets.replacingOccurrences(of: Rule.space, with: Rule.escapedSpace)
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
            } else if let path = NoteImage.destination(line), let source = owned[path],
                      let range = line.range(of: path, options: [.backwards, .literal]) {
                if destinations[path] == nil {
                    let ext = (source.name as NSString).pathExtension.lowercased()
                    let name = Rule.picture + String(pictures.count + Rule.first) + Rule.dot + ext
                    try LibraryFormat.validateName(name, file: true)
                    pictures.append(Picture(name: name, source: source))
                    destinations[path] = folder + Rule.separator + name
                }
                guard let replacement = destinations[path] else { throw Rule.failed }
                rendered.replaceSubrange(range, with: replacement)
            }
            output += rendered
            output += raw.substring(with: NSRange(location: content, length: end - content))
            offset = end
        }
        guard output.count <= Policy.maxNote, output.utf8.count <= Policy.maxRecord else { throw Rule.tooLarge }
        return (Data(output.utf8), pictures)
    }

    /// Stage and verify a private sibling on the destination volume. The
    /// enclosing directory appears in one exclusive rename after the final
    /// source and destination checks, never as a partial Markdown file.
    package func export(to parent: URL, excluding protected: [URL]) throws -> URL {
        try Task.checkCancellation()
        try BackupDestination.validateDirectory(parent)
        let target = parent.appending(path: name, directoryHint: .isDirectory)
        let roots = [library.root] + protected
        let folder = try LibraryFiles(publication: library.root)
        let before = try folder.read(Policy.manifest, limit: Policy.maxManifest)
        let live = try LibraryStore.loadSelection(at: library.root, ids: [document.id])
        guard live.id == library.id, live.revision == library.revision, let current = live.documents.first,
              current == document, current.body.utf8.elementsEqual(document.body.utf8),
              current.title.utf8.elementsEqual(document.title.utf8) else { throw Rule.stale }
        let (text, pictures) = try contents()
        var size = text.count
        for picture in pictures {
            size += try folder.byteCount(LibraryFormat.Original(picture.source).path, limit: Policy.maxBytes)
        }
        let destination = try BackupDestination(at: target, outside: roots, payloadBytes: size,
                                                fileCount: pictures.count + Rule.first)
        try destination.publish { stage in
            let handle = try BackupDestination.openDirectory(stage)
            defer { close(handle) }
            if !pictures.isEmpty {
                guard mkdirat(handle, assets, Rule.directoryMode) == .zero else { throw Rule.failed }
            }
            for picture in pictures {
                try Task.checkCancellation()
                let bytes = try LibraryStore.noteImage(picture.source, document: current.id, in: live)
                try Self.write(bytes, path: assets + Rule.separator + picture.name, in: handle, root: stage)
            }
            try Self.write(text, path: markdown, in: handle, root: stage)
            try folder.verifyDirectories()
            guard try folder.read(Policy.manifest, limit: Policy.maxManifest) == before else { throw Rule.stale }
        }
        Policy.logger.info("Exported Markdown, linked images: \(pictures.count, privacy: .public)")
        return target
    }

    private static func write(_ data: Data, path: String, in directory: Int32, root: URL) throws {
        let file = openat(directory, path, Rule.create, Rule.fileMode)
        guard file >= 0 else { throw Rule.failed }
        defer { close(file) }
        let stream = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        try stream.write(contentsOf: data)
        try stream.synchronize()
        let copy = root.appending(path: path, directoryHint: .notDirectory)
        guard try LibraryFiles.Identity.file(file).matches(directory, name: path),
              try LibraryFiles.readImport(copy) == data else { throw Rule.failed }
    }
}
