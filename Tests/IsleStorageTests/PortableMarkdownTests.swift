import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import IsleCore
@testable import IsleStorage

@Suite("单篇 Markdown 配图目录导出")
struct PortableMarkdownTests {
    private enum Sample {
        static let library = "日记", title = "散步 手记", other = "读者", section = "目的地"
        static let photo = "内页插图.png", extra = "其他附件.txt", note = "沿岸随记"
        static let shadow = "草稿资料内容", untouched = "保留原来的文件"
        static let edge = 8, bitDepth = 8, single = 1
        static let dots = "../测试:说明"
        static let encoded = "散步%20手记.assets/image-1.png"
        static let before = "目录里的标识.txt"
        static let line = "\n"
    }

    private let fm = FileManager.default
    private let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    private func fixture(_ run: (Library, URL) throws -> Void) throws {
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let parent = home.appending(path: Sample.section, directoryHint: .isDirectory)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        try run(LibraryStore.create(at: home.appending(path: Sample.library), name: Sample.library), parent)
    }

    private func picture(_ red: CGFloat) throws -> NoteImage {
        let bytes = NSMutableData()
        let context = try #require(CGContext(data: nil, width: Sample.edge, height: Sample.edge,
                                            bitsPerComponent: Sample.bitDepth, bytesPerRow: .zero,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: red, green: .zero, blue: .zero, alpha: 1)
        context.fill(CGRect(x: .zero, y: .zero, width: Sample.edge, height: Sample.edge))
        let output = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, Sample.single, nil))
        CGImageDestinationAddImage(output, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(output))
        return try NoteImage(bytes: bytes as Data, name: Sample.photo)
    }

    @Test("只收录正文使用的图，保留重复引用、图片说明和空行，异地导入还原正文")
    func roundtrip() throws {
        try fixture { library, parent in
            let image = try picture(.zero)
            let extra = home.appending(path: Sample.extra)
            try Data(Sample.shadow.utf8).write(to: extra)
            let repeated = "![河堤](\(image.path))"
            let raw = [Sample.note, "", repeated, "", image.markdown, ""].joined(separator: Sample.line)
            let input = Document(title: Sample.title, body: raw)
            let saved = try LibraryStore.save(input, in: library, importing: [extra], images: [image])
            let plan = try PortableMarkdown(try #require(saved.documents.first), in: saved)
            let folder = try plan.export(to: parent, excluding: [])
            #expect(folder.lastPathComponent == Sample.title)
            #expect(plan.markdown == Sample.title + ".md" && plan.assets == Sample.title + ".assets")
            #expect(try Set(fm.contentsOfDirectory(atPath: folder.path)) == [plan.markdown, plan.assets])
            let assets = folder.appending(path: plan.assets)
            let files = try fm.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
            #expect(files.count == Sample.single)
            let url = try #require(files.first)
            #expect(try Data(contentsOf: url) == image.bytes)
            let markdown = folder.appending(path: plan.markdown)
            let text = try String(contentsOf: markdown, encoding: .utf8)
            #expect(text == raw.replacingOccurrences(of: image.path, with: Sample.encoded))
            #expect(!text.contains(Sample.photo) && !text.contains(Sample.shadow))
            let receiver = try LibraryStore.create(at: home.appending(path: Sample.other), name: Sample.other)
            let imported = try LibraryStore.importFiles([ImportFile(url: markdown), ImportFile(url: url, folders: [plan.assets])],
                                                         into: receiver, collectPictures: true)
            let copy = try #require(imported.documents.first)
            #expect(imported.documents.count == Sample.single && imported.folders.isEmpty)
            #expect(copy.title == input.title && copy.body == input.body)
            #expect(copy.sources.filter { NoteImage.isImage($0.name) }.map(\.digest) == [image.digest])
            #expect(!copy.sources.contains(where: { $0.name == Sample.extra }))
            #expect(try LibraryStore.load(at: saved.root).revision == saved.revision)
        }
    }

    @Test("同一原图不同显示宽度可导出、带图导入和重开，源码中的示例不改写")
    func sizedPictures() throws {
        try fixture { library, parent in
            let image = try picture(.zero)
            let original = "  ![小桥](\(image.path))  "
            let first = try NoteImage.resizing(original, to: 320)
            let second = try NoteImage.resizing(image.markdown, to: 120)
            #expect(try NoteImage.resizing(first, to: nil) == original)
            #expect(NoteImage.displayWidth(in: first) == 320)
            #expect(NoteImage.destination(first) == image.path)
            #expect(NoteImage.used(image.path, in: second))
            let body = [first.clean, second].joined(separator: Sample.line)
            let input = Document(title: Sample.title, body: body)
            let saved = try LibraryStore.save(input, in: library, images: [image])
            let plan = try PortableMarkdown(try #require(saved.documents.first), in: saved)
            let folder = try plan.export(to: parent, excluding: [])
            let assets = folder.appending(path: plan.assets)
            let files = try fm.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
            try #require(files.count == Sample.single)
            let markdown = folder.appending(path: plan.markdown)
            #expect(try String(contentsOf: markdown, encoding: .utf8) == body.replacingOccurrences(of: image.path, with: Sample.encoded))
            let receiver = try LibraryStore.create(at: home.appending(path: Sample.other), name: Sample.other)
            let batch = [ImportFile(url: markdown), ImportFile(url: files[0], folders: [plan.assets])]
            let imported = try LibraryStore.importFiles(batch, into: receiver, collectPictures: true)
            let opened = try LibraryStore.load(at: imported.root)
            let copy = try #require(opened.documents.first)
            #expect(copy.body == body)
            #expect(copy.sources.filter { NoteImage.isImage($0.name) }.map(\.digest) == [image.digest])
            #expect(copy.sources.contains { $0.name == plan.markdown })
            let literal = String(repeating: "\u{60}", count: 3)
            let code = [literal, first, literal].joined(separator: Sample.line)
            #expect(try NoteImage.rewriting(code) { _ in Sample.encoded } == code)
        }
    }

    @Test("最长中文标题完整保留，配图目录仍能通过导入时的名称检查")
    func longTitle() throws {
        try fixture { library, parent in
            let image = try picture(.zero)
            let title = String(repeating: "岸", count: Policy.maxName)
            let input = Document(title: title, body: image.markdown)
            let saved = try LibraryStore.save(input, in: library, images: [image])
            let plan = try PortableMarkdown(try #require(saved.documents.first), in: saved)
            #expect(plan.name == title && plan.markdown == title + ".md")
            #expect(plan.assets.hasSuffix(".assets") && plan.assets.count == Policy.maxFolderName)
            #expect(try Organization.folderName(plan.assets) == plan.assets)
            let folder = try plan.export(to: parent, excluding: [])
            let assets = folder.appending(path: plan.assets)
            let files = try fm.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
            let batch = [ImportFile(url: folder.appending(path: plan.markdown))] +
                files.map { ImportFile(url: $0, folders: [plan.assets]) }
            let receiver = try LibraryStore.create(at: home.appending(path: Sample.other), name: Sample.other)
            let imported = try LibraryStore.importFiles(batch, into: receiver, collectPictures: true)
            let copy = try #require(imported.documents.first)
            #expect(copy.title == title && copy.body == input.body)
        }
    }

    @Test("达到每篇图片上限时仍保留全部图片，重导入时不增加重复文章")
    func maximumPictures() throws {
        try fixture { library, parent in
            let images = try (0..<Policy.maxFiles).map { try picture(CGFloat($0) / CGFloat(Policy.maxFiles)) }
            let body = images.map(\.markdown).joined(separator: Sample.line)
            let input = Document(title: Sample.title, body: body)
            let saved = try LibraryStore.save(input, in: library, images: images)
            let plan = try PortableMarkdown(try #require(saved.documents.first), in: saved)
            let folder = try plan.export(to: parent, excluding: [])
            let assets = folder.appending(path: plan.assets)
            let files = try fm.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
            #expect(files.count == Policy.maxFiles)
            let batch = [ImportFile(url: folder.appending(path: plan.markdown))] +
                files.map { ImportFile(url: $0, folders: [plan.assets]) }
            let receiver = try LibraryStore.create(at: home.appending(path: Sample.other), name: Sample.other)
            let imported = try LibraryStore.importFiles(batch, into: receiver, collectPictures: true)
            let copy = try #require(imported.documents.first)
            #expect(imported.documents.count == Sample.single && imported.folders.isEmpty)
            #expect(copy.title == input.title && copy.body == input.body)
            #expect(copy.sources.map(\.digest) == images.map(\.digest))
            let duplicate = try LibraryStore.importFiles(batch, into: imported, collectPictures: true)
            #expect(duplicate.revision == imported.revision)
        }
    }

    @Test("拒绝借用其他文章的图片，围栏、普通链接、网络链接和外部路径不会带出原图")
    func onlyOwnedAndRendered() throws {
        try fixture { library, parent in
            let foreign = try picture(.zero), attachment = try picture(1)
            let previous = try LibraryStore.save(Document(title: Sample.other, body: foreign.markdown), in: library,
                                                  images: [foreign])
            let borrowed = Document(title: Sample.title, body: foreign.markdown)
            do {
                _ = try LibraryStore.save(borrowed, in: previous)
                Issue.record("意外写入了另一篇文章的配图引用")
            } catch let problem as Problem {
                #expect(problem.message == NoteImage.missing.message)
            }
            let file = home.appending(path: Sample.photo)
            try attachment.bytes.write(to: file)
            let raw = ["~~~md", attachment.markdown, foreign.markdown, "~~~", "[配图](\(attachment.path))",
                       "![网站](https://example.invalid/a.png)", "![其他](../../隐私.png)"].joined(separator: "\r\n")
            let input = Document(title: Sample.title, body: raw)
            let saved = try LibraryStore.save(input, in: previous, importing: [file])
            let plan = try PortableMarkdown(try #require(saved.documents.first(where: { $0.id == input.id })), in: saved)
            let directory = try plan.export(to: parent, excluding: [])
            #expect(try fm.contentsOfDirectory(atPath: directory.path) == [plan.markdown])
            let fileURL = directory.appending(path: plan.markdown)
            #expect(try Data(contentsOf: fileURL) == Data(raw.utf8))
        }
    }

    @Test("标题不能创建上级路径，已有的目录和内容绝不被覆盖")
    func target() throws {
        try fixture { library, parent in
            let document = Document(title: Sample.dots, body: Sample.note)
            let saved = try LibraryStore.save(document, in: library)
            let plan = try PortableMarkdown(try #require(saved.documents.first), in: saved)
            let output = try plan.export(to: parent, excluding: [])
            #expect(!plan.name.contains("/") && !plan.name.contains(":") && !plan.name.hasPrefix("."))
            #expect(output.deletingLastPathComponent().path == parent.path)
            let sentinel = output.appending(path: Sample.before)
            try Data(Sample.untouched.utf8).write(to: sentinel)
            #expect(throws: Problem.self) { try plan.export(to: parent, excluding: []) }
            #expect(try Data(contentsOf: sentinel) == Data(Sample.untouched.utf8))
            #expect(try fm.contentsOfDirectory(atPath: parent.path) == [plan.name])
        }
    }

    @Test("本机资料、已挂载和未挂载的知识库、符号链接都不能作为目标")
    func protectLibraries() throws {
        try fixture { library, parent in
            let saved = try LibraryStore.save(Document(title: Sample.title, body: Sample.note), in: library)
            let plan = try PortableMarkdown(try #require(saved.documents.first), in: saved)
            let other = try LibraryStore.create(at: home.appending(path: Sample.other), name: Sample.other)
            let link = home.appending(path: Sample.before)
            try fm.createSymbolicLink(at: link, withDestinationURL: parent)
            #expect(throws: Problem.self) { try plan.export(to: parent, excluding: [home]) }
            #expect(throws: Problem.self) { try plan.export(to: link, excluding: []) }
            #expect(throws: Problem.self) { try plan.export(to: other.root, excluding: []) }
            #expect(throws: Problem.self) { try plan.export(to: saved.root.appending(path: Policy.originals), excluding: []) }
            #expect(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)
        }
    }

    @Test("引用图损坏或源文章已经更新时不产生半份目录")
    func sourceChanged() throws {
        try fixture { library, parent in
            let image = try picture(.zero)
            let initial = Document(title: Sample.title, body: image.markdown)
            let saved = try LibraryStore.save(initial, in: library, images: [image])
            var doc = try #require(saved.documents.first)
            let plan = try PortableMarkdown(doc, in: saved)
            doc.body += Sample.line + Sample.note
            let next = try LibraryStore.save(doc, in: saved)
            #expect(throws: Problem.self) { try plan.export(to: parent, excluding: []) }
            let changed = try PortableMarkdown(try #require(next.documents.first), in: next)
            let source = try #require(next.documents.first?.sources.first)
            let original = next.root.appending(path: LibraryFormat.Original(source).path)
            try Data(Sample.shadow.utf8).write(to: original)
            #expect(throws: Problem.self) { try changed.export(to: parent, excluding: []) }
            #expect(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)
        }
    }
}
