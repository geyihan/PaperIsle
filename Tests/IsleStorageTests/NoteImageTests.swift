import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
import IsleCore
@testable import IsleStorage

@Suite("Markdown 相对图片与跨库交付")
struct NoteImageTests {
    private enum Sample {
        static let name = "步道.png", folder = "步行.assets", note = "步行.md"
        static let title = "步行", alt = "路线", library = "散步手记", copy = "选集"
        static let image = "![路线](步行.assets/步道.png)"
        static let code = "```md\n" + image + "\n```"
        static let side = 10, count = 1
    }
    private let manager = FileManager.default
    private let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private func temporary(_ body: (Library, NoteImage) throws -> Void) throws {
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        let folder = home.appending(path: Sample.library)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let bytes = NSMutableData()
        let out = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, Sample.count, nil))
        let ctx = try #require(CGContext(data: nil, width: Sample.side, height: Sample.side, bitsPerComponent: 8,
                                        bytesPerRow: .zero, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(out, try #require(ctx.makeImage()), nil)
        try #require(CGImageDestinationFinalize(out))
        try body(LibraryStore.create(at: folder, name: Sample.library), NoteImage(bytes: bytes as Data, name: Sample.name))
    }

    @Test("原生 Markdown 在 Wiki 中以相对路径引用 Sources，重复粘贴和异地打开选集均只用一份原图")
    func delivery() throws {
        try temporary { library, image in
            let doc = Document(title: Sample.title, body: [image.markdown, image.markdown].joined(separator: "\n\n"))
            let saved = try LibraryStore.save(doc, in: library, images: [image])
            let source = try #require(saved.documents.first?.sources.first)
            #expect(saved.documents.first?.sources.count == Sample.count)
            #expect(NoteImage.path(for: source) == image.path)
            let page = try #require(try manager.contentsOfDirectory(at: saved.root.appending(path: LibraryFormat.wiki),
                                                                     includingPropertiesForKeys: nil).first)
            let text = try String(contentsOf: page, encoding: .utf8)
            #expect(text.contains(image.markdown) && !text.contains(home.path))
            #expect(try Data(contentsOf: page.deletingLastPathComponent().appending(path: image.path)) == image.bytes)
            let destination = home.appending(path: Sample.copy)
            try manager.createDirectory(at: destination, withIntermediateDirectories: false)
            _ = try LibraryStore.export(saved, to: destination, including: [doc.id])
            try manager.removeItem(at: saved.root)
            let other = try LibraryStore.load(at: destination)
            let shared = try #require(other.documents.first)
            let copied = try #require(shared.sources.first)
            #expect(shared.body == doc.body)
            #expect(try LibraryStore.noteImage(copied, document: shared.id, in: other) == image.bytes)
            #expect(throws: Problem.self) { try LibraryStore.noteImage(copied, document: UUID(), in: other) }
        }
    }

    @Test("拒绝删除正文仍引用的图片，移除正文引用后可正常移除原件")
    func remove() throws {
        try temporary { library, image in
            let saved = try LibraryStore.save(Document(title: Sample.title, body: image.markdown), in: library, images: [image])
            var old = try #require(saved.documents.first)
            let source = try #require(old.sources.first)
            #expect(throws: Problem.self) { try LibraryStore.save(old, in: saved, removing: [source.id]) }
            #expect(try LibraryStore.load(at: saved.root).revision == saved.revision)
            old.body = Sample.title
            let updated = try LibraryStore.save(old, in: saved, removing: [source.id])
            #expect(updated.documents.first?.sources.isEmpty == true)
        }
    }

    @Test("导入同批相对配图，保留原始 Markdown，不从围栏取路径，不重复生成文档")
    func directory() throws {
        try temporary { library, image in
            let folder = home.appending(path: Sample.folder)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            let url = folder.appending(path: Sample.name)
            let file = home.appending(path: Sample.note)
            let body = Sample.code + "\n\n" + Sample.image + "\n\n" + Sample.image
            try Data(body.utf8).write(to: file)
            try image.bytes.write(to: url)
            let inputs = [ImportFile(url: file), ImportFile(url: url, folders: [Sample.folder])]
            let next = try LibraryStore.importFiles(inputs, into: library, collectPictures: true)
            let doc = try #require(next.documents.first)
            #expect(next.documents.count == Sample.count && next.folders.isEmpty)
            #expect(doc.sources.count == inputs.count && doc.body.contains(Sample.code))
            #expect(doc.body.contains(image.path))
            #expect(try String(contentsOf: file, encoding: .utf8) == body)
            let same = try LibraryStore.importFiles(inputs, into: next, collectPictures: true)
            #expect(same.revision == next.revision)
        }
    }

    @Test("未勾选、联网、绝对路径和越界链接均不触发额外读取")
    func noImplicitReads() throws {
        try temporary { _, image in
            let file = ImportFile(url: home.appending(path: Sample.note))
            let selected = ImportFile(url: home.appending(path: Sample.name))
            let untrusted = [Sample.image, "![a](https://example.invalid/a.png)", "![b](/private/no.png)",
                             "![c](../../不在选集中.png)", "![d](file:///missing.png)"]
            var reads = [URL]()
            let batch = try MarkdownImageBatch(files: [file, selected], enabled: true) { url in
                reads.append(url)
                return url == file.url ? Data(untrusted.joined(separator: "\n").utf8) : image.bytes
            }
            #expect(reads == [file.url] && batch.articles.isEmpty && batch.consumed.isEmpty)
            for line in untrusted { #expect(NoteImage.destination(line) == nil) }
        }
    }

    @Test("坏图、粘贴未引用的图、伪装扩展名和符号链接都不能写入清单")
    func reject() throws {
        try temporary { library, image in
            let doc = Document(title: Sample.title, body: Sample.alt)
            #expect(throws: Problem.self) { try LibraryStore.save(doc, in: library, images: [image]) }
            #expect(throws: Problem.self) { try NoteImage(bytes: Data(), name: Sample.name) }
            #expect(throws: Problem.self) { try NoteImage(bytes: image.bytes, name: "伪装.jpeg") }
            let real = home.appending(path: Sample.name)
            let alias = home.appending(path: "别名.png")
            try image.bytes.write(to: real)
            try manager.createSymbolicLink(at: alias, withDestinationURL: real)
            #expect(throws: Problem.self) { try NoteImage(file: alias) }
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
        }
    }
}
