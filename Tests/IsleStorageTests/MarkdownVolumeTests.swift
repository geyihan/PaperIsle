import Foundation
import ImageIO
import IsleCore
@testable import IsleStorage
import Testing
import UniformTypeIdentifiers

@Suite("原生 Markdown 目录读写")
struct MarkdownVolumeTests {
    private enum Sample {
        static let library = "示例", title = "溪谷 游记", renamed = "午后 记录", copy = "副本"
        static let folder = "路线", newFolder = "徒步 路线", target = "路线说明"
        static let body = "清晨出发。\n\n溪水很浅。", changed = "外部补记。\n\n沿小路返回。"
        static let addition = "\n\n补充返程时间。", note = "外部笔记"
        static let tags = ["旅行"], editedTags = ["行程", "山林"], finalTags = ["归档"]
        static let fields = ["天气": "晴"]
        static let externalYAML = "# 保留编辑器格式\r\nid: external-note\r\neditor:\r\n  folded: true\r\n"
        static let markerKeys: Set<String> = ["schema", "id", "name"]
        static let fieldKeys: Set<String> = ["attributes", "references", "position"]
        static let media = "sources", photo = "石桥.png", side = 8, bits = 8, images = 1
        static let start = "![\(NoteImage.label)](", end = ")", space = "%20"

        static func replacement(_ id: UUID) -> Data {
            let tags = editedTags.map { "  - " + $0 }.joined(separator: "\r\n")
            let yaml = "---\r\npaperisle-id: \(id.uuidString)\r\n" + externalYAML + "tags:\r\n" + tags + "\r\n---\r\n"
            return Data((yaml + changed).utf8)
        }
    }

    private let fs = FileManager.default

    private func fixture(_ body: (Library, URL) throws -> Void) throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fs.removeItem(at: root) }
        let library = try LibraryStore.createMarkdown(at: root, name: Sample.library)
        try #require(library.markdownNative)
        try body(library, root.appending(path: LibraryFormat.wiki, directoryHint: .isDirectory))
    }

    private func file(_ directory: URL, title: String = Sample.title) -> URL {
        directory.appending(path: title + MarkdownPolicy.markdown, directoryHint: .notDirectory)
    }

    private func header(_ url: URL) throws -> MarkdownHeader {
        try MarkdownHeader(String(contentsOf: url, encoding: .utf8))
    }

    private func fields(_ url: URL) throws -> Set<String> {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let values = try #require(object as? [String: Any])
        return Set(values.keys)
    }

    @Test("普通文档直接以标题命名，根标志与正文之外无需额外记录")
    func nativeSave() throws {
        try fixture { base, wiki in
            let marker = base.root.appending(path: Policy.manifest)
            let prior = try Data(contentsOf: marker)
            #expect(try fields(marker) == Sample.markerKeys)
            let document = Document(title: Sample.title, body: Sample.body, tags: Sample.tags)
            let saved = try LibraryStore.save(document, in: base)
            let url = file(wiki)
            #expect(try fs.contentsOfDirectory(atPath: wiki.path) == [url.lastPathComponent])
            let parsed = try header(url)
            #expect(parsed.id == document.id)
            #expect(parsed.tags == Sample.tags)
            #expect(parsed.body.utf8.elementsEqual(Sample.body.utf8))
            #expect(try Data(contentsOf: marker) == prior)
            #expect(!fs.fileExists(atPath: base.root.appending(path: MarkdownPolicy.record(document.id)).path))
            #expect(try fs.contentsOfDirectory(atPath: base.root.appending(path: Policy.originals).path).isEmpty)
            let opened = try LibraryStore.load(at: base.root)
            #expect(opened.markdownNative && opened.pendingIdentities.isEmpty)
            #expect(opened.id == base.id && opened.revision != base.revision)
            #expect(opened.revision == saved.revision && opened.documents == saved.documents)
            #expect(opened.documents.first?.title == Sample.title)
        }
    }

    @Test("原子替换正文和标签后拒绝旧快照，新快照写回保留其他 YAML 及换行")
    func atomicEdit() throws {
        try fixture { base, wiki in
            let document = Document(title: Sample.title, body: Sample.body, tags: Sample.tags)
            let saved = try LibraryStore.save(document, in: base)
            let url = file(wiki)
            let external = Sample.replacement(document.id)
            try external.write(to: url, options: .atomic)
            let opened = try LibraryStore.load(at: base.root)
            var current = try #require(opened.documents.first)
            #expect(opened.revision != saved.revision)
            #expect(current.id == document.id && current.body == Sample.changed)
            #expect(current.tags == Sample.editedTags)
            var stale = try #require(saved.documents.first)
            stale.body += Sample.addition
            #expect(throws: Problem.self) { try LibraryStore.save(stale, in: saved) }
            #expect(try Data(contentsOf: url) == external)
            current.body += Sample.addition
            current.tags = Sample.finalTags
            let next = try LibraryStore.save(current, in: opened)
            let bytes = try Data(contentsOf: url)
            #expect(bytes.range(of: Data(Sample.externalYAML.utf8)) != nil)
            let parsed = try header(url)
            #expect(parsed.id == document.id && parsed.tags == current.tags)
            #expect(parsed.body.utf8.elementsEqual(current.body.utf8))
            #expect(try LibraryStore.load(at: base.root).documents == next.documents)
        }
    }

    @Test("外部改名并编辑保留文档身份，复制同一标识时拒绝选择任一路径")
    func renameAndDuplicate() throws {
        try fixture { base, wiki in
            let doc = Document(title: Sample.title, body: Sample.body, attributes: Sample.fields)
            let saved = try LibraryStore.save(doc, in: base)
            let renamed = file(wiki, title: Sample.renamed)
            try fs.moveItem(at: file(wiki), to: renamed)
            let raw = try String(contentsOf: renamed, encoding: .utf8)
            let bytes = Data(raw.replacingOccurrences(of: Sample.body, with: Sample.changed).utf8)
            try bytes.write(to: renamed, options: .atomic)
            let updated = try LibraryStore.load(at: base.root)
            let current = try #require(updated.documents.first)
            #expect(updated.revision != saved.revision && updated.pendingIdentities.isEmpty)
            #expect(current.id == doc.id && current.title == Sample.renamed)
            #expect(current.body == Sample.changed && current.attributes == Sample.fields)
            let copy = file(wiki, title: Sample.copy)
            try fs.copyItem(at: renamed, to: copy)
            #expect(throws: Problem.self) { try LibraryStore.load(at: base.root) }
            #expect(throws: Problem.self) { try LibraryStore.save(current, in: updated) }
            #expect(try Data(contentsOf: copy) == bytes)
            #expect(try Data(contentsOf: renamed) == bytes)
            try fs.removeItem(at: copy)
            #expect(try LibraryStore.load(at: base.root).documents == updated.documents)
        }
    }

    @Test("外部移动文档与重命名目录后，锚点保持目录身份")
    func externalMove() throws {
        try fixture { base, wiki in
            let folder = LibraryFolder(name: Sample.folder)
            let tree = try LibraryStore.organize(.create(folder), in: base)
            let doc = Document(title: Sample.title, body: Sample.body)
            let saved = try LibraryStore.save(doc, in: tree)
            let directory = wiki.appending(path: folder.name, directoryHint: .isDirectory)
            let anchor = Data(folder.id.uuidString.utf8)
            #expect(try Data(contentsOf: directory.appending(path: MarkdownPolicy.anchor)) == anchor)
            try fs.moveItem(at: file(wiki), to: file(directory))
            let moved = try LibraryStore.load(at: base.root)
            #expect(moved.revision != saved.revision && moved.documents.first?.id == doc.id)
            #expect(moved.documents.first?.folderID == folder.id)
            let renamed = wiki.appending(path: Sample.newFolder, directoryHint: .isDirectory)
            try fs.moveItem(at: directory, to: renamed)
            let next = try LibraryStore.load(at: base.root)
            #expect(next.revision != moved.revision && next.pendingIdentities.isEmpty)
            #expect(next.folders == [LibraryFolder(id: folder.id, name: Sample.newFolder)])
            #expect(next.documents == moved.documents)
            #expect(try Data(contentsOf: renamed.appending(path: MarkdownPolicy.anchor)) == anchor)
            #expect(try header(file(renamed)).id == doc.id)
        }
    }

    @Test("同一路径换成缺标识正文后只读扫描，不继承先前标识或属性")
    func unboundFile() throws {
        try fixture { base, wiki in
            let doc = Document(title: Sample.title, body: Sample.body, attributes: Sample.fields)
            _ = try LibraryStore.save(doc, in: base)
            let url = file(wiki)
            let bytes = Data(Sample.note.utf8)
            try bytes.write(to: url, options: .atomic)
            let before = try Set(fs.subpathsOfDirectory(atPath: base.root.path))
            let marker = base.root.appending(path: Policy.manifest)
            let sidecar = base.root.appending(path: MarkdownPolicy.record(doc.id))
            let initial = try Data(contentsOf: marker)
            let metadata = try Data(contentsOf: sidecar)
            let opened = try LibraryStore.load(at: base.root)
            let candidate = try #require(opened.documents.first)
            #expect(candidate.id != doc.id && candidate.attributes.isEmpty)
            #expect(candidate.body == Sample.note)
            let path = LibraryFormat.wiki + MarkdownPolicy.separator + url.lastPathComponent
            #expect(opened.pendingIdentities == [candidate.id: path])
            #expect(try LibraryStore.load(at: base.root).pendingIdentities == opened.pendingIdentities)
            #expect(try Set(fs.subpathsOfDirectory(atPath: base.root.path)) == before)
            #expect(try Data(contentsOf: url) == bytes)
            #expect(try Data(contentsOf: marker) == initial)
            #expect(try Data(contentsOf: sidecar) == metadata)
            var edit = candidate
            edit.body += Sample.addition
            #expect(throws: Problem.self) { try LibraryStore.save(edit, in: opened) }
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test("不可推导的属性、链接与顺序按文档标识分开记录，排序不改正文")
    func perDocumentFields() throws {
        try fixture { base, wiki in
            let target = Document(title: Sample.target, body: Sample.note)
            let initial = try LibraryStore.save(target, in: base)
            let doc = Document(title: Sample.title, body: "[[\(target.title)]]\n" + Sample.body,
                               tags: Sample.tags, attributes: Sample.fields)
            let saved = try LibraryStore.save(doc, in: initial)
            let plain = base.root.appending(path: MarkdownPolicy.record(target.id))
            let record = base.root.appending(path: MarkdownPolicy.record(doc.id))
            #expect(!fs.fileExists(atPath: plain.path))
            let before = try Data(contentsOf: file(wiki))
            let ordered = try LibraryStore.organize(.orderDocuments(nil, [doc.id, target.id]), in: saved)
            #expect(try Data(contentsOf: file(wiki)) == before)
            #expect(try fields(record) == Sample.fieldKeys)
            #expect(try fields(plain) == ["position"])
            let decoded = try JSONDecoder().decode(MarkdownPolicy.Record.self, from: Data(contentsOf: record))
            #expect(decoded.references == [target.title: target.id])
            #expect(decoded.attributes == Sample.fields && decoded.position == Int.zero)
            let reopened = try LibraryStore.load(at: base.root)
            #expect(ordered.documents == reopened.documents)
            let current = try #require(reopened.documents.first { $0.id == doc.id })
            #expect(current.tags == Sample.tags && current.body == doc.body)
            #expect(current.references == [target.title: target.id])
            #expect(current.attributes == Sample.fields && current.position == Int.zero)
        }
    }

    private func makeImage() throws -> NoteImage {
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString,
                                                                        Sample.images, nil))
        let surface = try #require(CGContext(data: nil, width: Sample.side, height: Sample.side,
                                             bitsPerComponent: Sample.bits, bytesPerRow: .zero,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(destination, try #require(surface.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return try NoteImage(bytes: bytes as Data, name: Sample.photo)
    }

    /// Resolve the on-disk relative link independently of the store's in-memory source paths.
    private func picture(_ directory: URL, image: NoteImage) throws -> URL {
        let row = try header(file(directory)).body
        try #require(row.hasPrefix(Sample.start) && row.hasSuffix(Sample.end))
        let raw = String(row.dropFirst(Sample.start.count).dropLast(Sample.end.count))
        #expect(raw.contains(Sample.space))
        let relative = try #require(raw.removingPercentEncoding)
        let location = directory.appending(path: relative).standardizedFileURL
        let expected = directory.appending(path: Sample.title + WikiLayout.assets, directoryHint: .isDirectory)
        try #require(location.deletingLastPathComponent().path == expected.path)
        #expect(try Data(contentsOf: location) == image.bytes)
        return location
    }

    @Test("原生库移动保留宽度，外部改宽后重新读取仍指向原图")
    func sizedPicture() throws {
        try fixture { base, wiki in
            let image = try makeImage()
            let folder = LibraryFolder(name: Sample.folder)
            let tree = try LibraryStore.organize(.create(folder), in: base)
            let doc = Document(title: Sample.title, body: try NoteImage.resizing(image.markdown, to: 320))
            let saved = try LibraryStore.save(doc, in: tree, images: [image])
            let moved = try LibraryStore.organize(.moveDocuments([doc.id], folder.id), in: saved, imagePolicy: .move)
            let directory = wiki.appending(path: folder.name)
            let url = file(directory)
            let source = try String(contentsOf: url, encoding: .utf8)
            let original = try header(url).body
            #expect(NoteImage.displayWidth(in: original) == 320)
            let path = try #require(NoteImage.destination(original, matches: { _ in true })?.removingPercentEncoding)
            #expect(try Data(contentsOf: directory.appending(path: path)) == image.bytes)
            let edited = source.replacingOccurrences(of: NoteImage.title(width: 320), with: NoteImage.title(width: 480))
            try edited.write(to: url, atomically: true, encoding: .utf8)
            let opened = try LibraryStore.load(at: moved.root)
            let current = try #require(opened.documents.first)
            #expect(current.id == doc.id)
            let expected = try NoteImage.resizing(image.markdown, to: 480)
            #expect(current.body == expected)
            #expect(current.sources.first?.digest == image.digest)
        }
    }

    @Test("带图文档移动后相对链接仍可解析，原件和文档身份不变")
    func movePictures() throws {
        try fixture { base, wiki in
            let image = try makeImage()
            let folder = LibraryFolder(name: Sample.folder)
            let tree = try LibraryStore.organize(.create(folder), in: base)
            let doc = Document(title: Sample.title, body: image.markdown)
            let saved = try LibraryStore.save(doc, in: tree, images: [image])
            let source = try #require(saved.documents.first?.sources.first)
            let record = base.root.appending(path: MarkdownPolicy.record(doc.id))
            #expect(try fields(record) == [Sample.media])
            let prior = try picture(wiki, image: image)
            let moved = try LibraryStore.organize(.moveDocuments([doc.id], folder.id), in: saved, imagePolicy: .move)
            let destination = wiki.appending(path: folder.name, directoryHint: .isDirectory)
            let current = try picture(destination, image: image)
            #expect(current.lastPathComponent == prior.lastPathComponent)
            #expect(!fs.fileExists(atPath: prior.path))
            #expect(!fs.fileExists(atPath: file(wiki).path))
            #expect(try header(file(destination)).id == doc.id)
            let reopened = try LibraryStore.load(at: base.root)
            #expect(reopened.documents == moved.documents)
            let note = try #require(reopened.documents.first)
            #expect(note.id == doc.id && note.folderID == folder.id)
            #expect(note.body == image.markdown && note.sources == [source])
            #expect(try LibraryStore.noteImage(source, document: note.id, in: reopened) == image.bytes)
        }
    }

    @Test("现有平铺与分层库保持原格式和外部修改保护")
    func legacyLayouts() throws {
        for hierarchical in [false, true] {
            let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            defer { try? fs.removeItem(at: root) }
            let base = try LibraryStore.create(at: root, name: Sample.library, hierarchical: hierarchical)
            let doc = Document(title: Sample.title, body: Sample.body)
            let saved = try LibraryStore.save(doc, in: base)
            let marker = root.appending(path: Policy.manifest)
            let prior = try Data(contentsOf: marker)
            let legacy = try LibraryFormat.Manifest.validated(prior)
            #expect(legacy.schema == (hierarchical ? Policy.hierarchicalSchema : Policy.schema))
            let reopened = try LibraryStore.load(at: root)
            #expect(!reopened.markdownNative && reopened.hierarchical == hierarchical)
            #expect(reopened.pendingIdentities.isEmpty && reopened.documents == saved.documents)
            let page = try #require(legacy.documents.first)
            let visible = hierarchical ? file(root.appending(path: LibraryFormat.wiki)) : root.appending(path: page.path)
            let external = Data(Sample.changed.utf8)
            try external.write(to: visible, options: .atomic)
            #expect(throws: Problem.self) { try LibraryStore.load(at: root) }
            #expect(throws: Problem.self) { try LibraryStore.save(doc, in: reopened) }
            #expect(try Data(contentsOf: visible) == external)
            #expect(try Data(contentsOf: marker) == prior)
            #expect(!fs.fileExists(atPath: root.appending(path: MarkdownPolicy.metadata).path))
        }
    }
}
