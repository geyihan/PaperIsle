import CoreGraphics
import Foundation
import ImageIO
import IsleCore
import IsleStorage
import Testing
import UniformTypeIdentifiers
@testable import IsleMCP

@Suite("MCP 文档配图与图片附件")
struct ImageToolTests {
    private enum Sample {
        static let book = "步道图册", folder = "公开路线", child = "山谷"
        static let image = "路线.png", note = "路线说明", other = "附件页"
        static let external = "![未导入](https://example.invalid/path.png)"
        static let width = 31, height = 17, bits = 8, frames = 1
    }

    private func picture(width: Int = Sample.width) throws -> NoteImage {
        let bytes = NSMutableData()
        let out = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, Sample.frames, nil))
        let context = try #require(CGContext(data: nil, width: width, height: Sample.height,
                                             bitsPerComponent: Sample.bits, bytesPerRow: .zero,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(out, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(out))
        return try NoteImage(bytes: bytes as Data, name: Sample.image)
    }

    private struct Fixture {
        let book: Library
        let note: Document
        let other: Document
        let image: NoteImage
        let folder: UUID

        func grant(previews: Bool, restricted: Bool = true) throws -> FixtureReader {
            var record: Object = ["id": book.id.uuidString, "path": book.root.path]
            if restricted { record["folderIDs"] = [folder.uuidString] }
            if previews { record["imagePreviews"] = true }
            return try FixtureReader(grant: JSONDecoder().decode(MCPAccess.Grant.self, from: ToolResult.encode(record)))
        }

        func request(_ doc: Document, revision: Bool = true) throws -> Object {
            var args: Object = ["library_id": book.id.uuidString, "topic_id": doc.id.uuidString,
                                "source_id": try #require(doc.sources.first).id.uuidString]
            if revision { args["revision"] = book.revision.uuidString }
            return args
        }
    }

    private func withLibrary(hierarchical: Bool = true, test: (Fixture) throws -> Void) throws {
        let fs = FileManager.default
        let dir = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: dir) }
        var library = try LibraryStore.create(at: dir.appending(path: Sample.book), name: Sample.book,
                                              hierarchical: hierarchical)
        let folder = LibraryFolder(name: Sample.folder)
        let child = LibraryFolder(name: Sample.child, parentID: folder.id)
        library = try LibraryStore.organize(.create(folder), in: library)
        library = try LibraryStore.organize(.create(child), in: library)
        let image = try picture()
        let body = [image.markdown, Sample.external, image.markdown].joined(separator: "\n\n")
        let note = Document(title: Sample.note, body: body, folderID: child.id)
        library = try LibraryStore.save(note, in: library, images: [image])
        // Same bytes and name, different source ID and outside the allowed directory.
        let file = dir.appending(path: image.name)
        try image.bytes.write(to: file)
        let other = Document(title: Sample.other, body: "")
        library = try LibraryStore.save(other, in: library, importing: [file])
        try test(Fixture(book: library, note: #require(library.documents.first { $0.id == note.id }),
                         other: #require(library.documents.first { $0.id == other.id }), image: image, folder: folder.id))
    }

    private func metadata(_ reply: Object) throws -> Object {
        #expect(reply["isError"] as? Bool == false)
        let blocks = try #require(reply["content"] as? [Object])
        let json = try #require(blocks.first?["text"] as? String)
        return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object)
    }

    private func failure(_ reply: Object, _ expected: ToolFailure = .unavailable) throws {
        #expect(reply["isError"] as? Bool == true)
        let blocks = try #require(reply["content"] as? [Object])
        #expect(blocks.count == 1)
        #expect(blocks.first?["text"] as? String == expected.rawValue)
        #expect(blocks.first?["data"] == nil)
    }

    @Test("正文重复配图只列一次，支持新旧磁盘布局，零文字段附件也能读取", arguments: [false, true])
    func read(hierarchical: Bool) throws {
        try withLibrary(hierarchical: hierarchical) { fixture in
            for doc in [fixture.note, fixture.other] {
                let grant = try fixture.grant(previews: true, restricted: doc.id == fixture.note.id)
                let request = try fixture.request(doc)
                let topic = request.filter { $0.key != "source_id" }
                let listing = LibraryTool.topic.call(topic) { [grant] }
                let detail = try metadata(listing)
                #expect((listing["content"] as? [Object])?.count == 1)
                #expect(detail["image_count"] as? Int == 1)
                let sources = try #require(detail["sources"] as? [Object])
                #expect(sources.count == 1)
                #expect(sources.first?["segments"] as? Int == .zero)
                #expect(sources.first?["image_preview"] as? Bool == true)
                #expect(sources.first?["source_id"] as? String == request["source_id"] as? String)
                let reference = sources.first?["markdown_path"] as? String
                #expect(reference == (doc.id == fixture.note.id ? fixture.image.path : nil))
                let response = LibraryTool.image.call(request) { [grant] }
                let info = try metadata(response)
                #expect(info["width"] as? Int == Sample.width)
                #expect(info["height"] as? Int == Sample.height)
                #expect(info["source_id"] as? String == request["source_id"] as? String)
                let blocks = try #require(response["content"] as? [Object])
                #expect(blocks.count == 2)
                #expect(blocks.last?["type"] as? String == "image")
                #expect(blocks.last?["mimeType"] as? String == info["mime_type"] as? String)
                let base64 = try #require(blocks.last?["data"] as? String)
                let data = try #require(Data(base64Encoded: base64))
                let decoded = try #require(CGImageSourceCreateWithData(data as CFData, nil))
                #expect(CGImageSourceCreateImageAtIndex(decoded, .zero, nil) != nil)
                #expect(ToolPayload.outputLimit(for: ["result": response]) == ProtocolConfig.maxImageOutputBytes)
                #expect(ToolPayload.outputLimit(for: ["result": listing]) == ProtocolConfig.maxOutputBytes)
            }
        }
    }

    @Test("满额同名配图，正文顺序与来源顺序相反，按引用逐张读回")
    func multiplePictures() throws {
        try withLibrary { fixture in
            let images = try (0..<Policy.maxFiles).map { try picture(width: Sample.width + $0) }
            let body = images.reversed().map(\.markdown).joined(separator: "\n\n")
            let note = Document(title: Sample.note + "合集", body: body, folderID: fixture.folder)
            let book = try LibraryStore.save(note, in: fixture.book, images: images)
            let grant = try fixture.grant(previews: true)
            let args: Object = ["library_id": book.id.uuidString, "topic_id": note.id.uuidString,
                                "revision": book.revision.uuidString]
            let detail = try metadata(LibraryTool.topic.call(args) { [grant] })
            let sources = try #require(detail["sources"] as? [Object])
            #expect(sources.count == images.count)
            for (index, image) in images.enumerated() {
                let item = try #require(sources.first { $0["markdown_path"] as? String == image.path })
                var request = args
                request["source_id"] = try #require(item["source_id"] as? String)
                let info = try metadata(LibraryTool.image.call(request) { [grant] })
                #expect(info["width"] as? Int == Sample.width + index)
                #expect(info["name"] as? String == Sample.image)
            }
        }
    }

    @Test("同图跨文档不可串读，旧授权不自动扩展，预览生成中撤权丢弃图片")
    func scope() throws {
        try withLibrary { fixture in
            let on = try fixture.grant(previews: true), off = try fixture.grant(previews: false)
            let request = try fixture.request(fixture.note)
            let other = try fixture.request(fixture.other)
            var mixed = request
            mixed["source_id"] = other["source_id"]
            for args in [mixed, other] {
                try failure(LibraryTool.image.call(args) { [on] })
            }
            try failure(LibraryTool.image.call(request) { [off] }, .imageDisabled)
            let topic = request.filter { $0.key != "source_id" }
            let text = try metadata(LibraryTool.topic.call(topic) { [off] })
            #expect((text["sources"] as? [Object])?.first?["image_preview"] as? Bool == false)
            var reads = 0
            let revoked = LibraryTool.image.call(request) {
                reads += 1
                return [reads == 1 ? on : off]
            }
            #expect(reads == 2)
            try failure(revoked, .changed)
            _ = try LibraryStore.organize(.moveDocuments([fixture.note.id], nil), in: fixture.book)
            try failure(LibraryTool.image.call(request) { [on] }, .revision)
            try failure(LibraryTool.image.call(fixture.request(fixture.note, revision: false)) { [on] })
        }
    }

    @Test("拒绝已替换的图片和指向同内容的符号链接")
    func tampering() throws {
        try withLibrary { fixture in
            let grant = try fixture.grant(previews: true)
            let args = try fixture.request(fixture.note)
            let file = try LibraryStore.sourceURL(#require(fixture.note.sources.first), in: fixture.book)
            try Data(Sample.external.utf8).write(to: file, options: .atomic)
            try failure(LibraryTool.image.call(args) { [grant] })
            try FileManager.default.removeItem(at: file)
            let external = fixture.book.root.deletingLastPathComponent().appending(path: fixture.image.name)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: external)
            try failure(LibraryTool.image.call(args) { [grant] })
        }
    }
}
