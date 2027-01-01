import Darwin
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
        static let linkTitle = "abcdefgh", newline = "\n", fence = "~~~"

        static func label(_ mask: Int) -> String {
            linkTitle.enumerated().map { offset, letter in
                (mask & (1 << offset)) == .zero ? String(letter) : letter.uppercased()
            }.joined()
        }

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

    private func expectRejected(_ library: Library, article: URL, reason: Problem,
                                _ save: () throws -> Library) throws {
        let bytes = try Data(contentsOf: article)
        do {
            _ = try save()
            Issue.record("原生库接受了无法按预览内容重开的改动")
        } catch let problem as Problem {
            #expect(problem.message == reason.message)
        }
        #expect(try Data(contentsOf: article) == bytes)
        let reopened = try LibraryStore.load(at: library.root)
        #expect(reopened.revision == library.revision && reopened.documents == library.documents)
    }

    @Test("旧版行内代码识别变化后推断超过上限，仍能开库、改库名和修正文档")
    func existingLinkOverflow() throws {
        try fixture { base, wiki in
            let target = Document(title: Sample.linkTitle, body: Sample.note)
            let initial = try LibraryStore.save(target, in: base)
            let doc = Document(title: Sample.title, body: Sample.body)
            let saved = try LibraryStore.save(doc, in: initial)
            let article = file(wiki)
            let tick = "\u{60}"
            let labels = (0...Policy.maxReferences).map { "[[\(Sample.label($0))]]" }.joined()
            let body = tick + labels + tick + tick
            let text = try header(article).render(id: doc.id, tags: [], body: body)
            try Data(text.utf8).write(to: article, options: .atomic)
            let reopened = try LibraryStore.load(at: saved.root)
            var note = try #require(reopened.documents.first { $0.id == doc.id })
            #expect(note.references.isEmpty && note.body == body)
            let renamed = try LibraryStore.organize(.renameLibrary(Sample.renamed), in: reopened)
            #expect(try Data(contentsOf: article) == Data(text.utf8))
            note.tags = Sample.tags
            note.attributes = Sample.fields
            let tagged = try LibraryStore.save(note, in: renamed)
            let checked = try LibraryStore.load(at: tagged.root)
            note = try #require(checked.documents.first { $0.id == doc.id })
            #expect(note.tags == Sample.tags && note.attributes == Sample.fields)
            #expect(note.references.isEmpty && note.body.utf8.elementsEqual(body.utf8))
            note.body = WikiLinks.appending(target.title, to: Sample.body)
            let repaired = try LibraryStore.save(note, in: checked)
            #expect(repaired.documents.first { $0.id == doc.id }?.references == [target.title: target.id])
        }
    }

    @Test("保留现有绑定时按原生库重新推导的双链总数检查上限")
    func projectedLinkLimit() throws {
        try fixture { base, wiki in
            let target = Document(title: Sample.linkTitle, body: Sample.note)
            let initial = try LibraryStore.save(target, in: base)
            let doc = Document(title: Sample.title, body: Sample.body)
            let saved = try LibraryStore.save(doc, in: initial)
            var note = try #require(saved.documents.first { $0.id == doc.id })
            for index in 0..<Policy.maxReferences {
                note.body = WikiLinks.appending(Sample.label(index), to: note.body)
            }
            let full = try LibraryStore.save(note, in: saved, links: .preserve)
            var extra = try #require(full.documents.first { $0.id == doc.id })
            try #require(extra.references.count == Policy.maxReferences)
            #expect(extra.references.values.allSatisfy { $0 == target.id })
            extra.body = WikiLinks.appending(Sample.label(Policy.maxReferences), to: extra.body)
            try expectRejected(full, article: file(wiki), reason: WikiLinks.tooMany) {
                try LibraryStore.save(extra, in: full, links: .preserve)
            }
        }
    }

    @Test("未解析的双链不占绑定容量，新增目标前也复核原有文章")
    func resolvingEarlierLinks() throws {
        try fixture { base, wiki in
            var doc = Document(title: Sample.title, body: Sample.body)
            for index in 0...Policy.maxReferences {
                doc.body = WikiLinks.appending(Sample.label(index), to: doc.body)
            }
            let saved = try LibraryStore.save(doc, in: base)
            try #require(saved.documents.first?.references.isEmpty == true)
            let target = Document(title: Sample.linkTitle, body: Sample.note)
            try expectRejected(saved, article: file(wiki), reason: WikiLinks.tooMany) {
                try LibraryStore.save(target, in: saved)
            }
            #expect(!fs.fileExists(atPath: file(wiki, title: target.title).path))
        }
    }

    @Test("原生相对图片行不能改变回读正文或引用未输出的配图，代码示例和内部图片可保留")
    func projectedImageLinks() throws {
        try fixture { base, wiki in
            let image = try makeImage()
            let doc = Document(title: Sample.title, body: image.markdown)
            let saved = try LibraryStore.save(doc, in: base, images: [image])
            let article = file(wiki)
            let visible = try header(article).body
            let asset = try picture(wiki, image: image)
            var note = try #require(saved.documents.first)
            note.body += Sample.newline + visible
            try expectRejected(saved, article: article, reason: MarkdownPolicy.imageConflict) {
                try LibraryStore.save(note, in: saved, links: .preserve)
            }
            #expect(try Data(contentsOf: asset) == image.bytes)

            note.body = Sample.body
            let plain = try LibraryStore.save(note, in: saved)
            var edited = try #require(plain.documents.first)
            try #require(edited.sources.first?.digest == image.digest && !fs.fileExists(atPath: asset.path))
            edited.body += Sample.newline + visible
            try expectRejected(plain, article: article, reason: MarkdownPolicy.imageConflict) {
                try LibraryStore.save(edited, in: plain, links: .preserve)
            }
            #expect(!fs.fileExists(atPath: asset.path))

            edited.body = [Sample.body, Sample.fence, visible, Sample.fence, image.markdown]
                .joined(separator: Sample.newline)
            let valid = try LibraryStore.save(edited, in: plain, links: .preserve)
            let reopened = try LibraryStore.load(at: valid.root)
            let current = try #require(reopened.documents.first)
            #expect(current.body.utf8.elementsEqual(edited.body.utf8))
            #expect(try Data(contentsOf: asset) == image.bytes)
        }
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

    @Test("移走配图前复核身份及同名占位，保留外部同字节换件和原有正文", arguments: [true, false])
    func pictureReplacedBeforeMove(placeholder: Bool) throws {
        try fixture { base, wiki in
            let image = try makeImage()
            let folder = LibraryFolder(name: Sample.folder)
            let tree = try LibraryStore.organize(.create(folder), in: base)
            let note = Document(title: Sample.title, body: image.markdown)
            let saved = try LibraryStore.save(note, in: tree, images: [image])
            let asset = try picture(wiki, image: image)
            let twin = asset.deletingLastPathComponent().appending(path:
                MarkdownDisk.Rule.dot + asset.lastPathComponent + MarkdownDisk.Rule.placeholder)
            let article = file(wiki)
            let prior = try Data(contentsOf: article)
            try LibraryFiles.inspectRoot(saved.root) { fd in
                try #require(flock(fd, LOCK_EX | LOCK_NB) == .zero)
                defer { _ = flock(fd, LOCK_UN) }
                var disk = MarkdownDisk(root: saved.root, fd: fd)
                disk.captureForWriting = true
                let volume = try MarkdownVolume(disk: disk, marker: .init(id: saved.id, name: saved.name))
                var next = volume.manifest
                let index = try #require(next.documents.indices.first)
                next.documents[index].folderID = folder.id
                if placeholder {
                    try Data().write(to: twin)
                } else {
                    try image.bytes.write(to: asset, options: .atomic)
                }
                #expect(throws: Problem.self) {
                    try volume.publish(next, rootFD: fd, verifyRoot: {})
                }
            }
            #expect(try Data(contentsOf: article) == prior)
            #expect(try Data(contentsOf: asset) == image.bytes)
            if placeholder { try fs.removeItem(at: twin) }
            let reloaded = try LibraryStore.load(at: saved.root)
            #expect(reloaded.documents == saved.documents)
            let moved = try LibraryStore.organize(.moveDocuments([note.id], folder.id), in: reloaded, imagePolicy: .move)
            #expect(moved.documents.first?.folderID == folder.id)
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
