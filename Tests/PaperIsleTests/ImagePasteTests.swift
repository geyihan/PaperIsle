import AppKit
import ImageIO
import UniformTypeIdentifiers
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
@Suite("编辑器粘贴图片")
struct ImagePasteTests {
    private enum Sample {
        static let file = "路线.png", title = "路线", library = "散步手记", text = "散步记录"
        static let content = "沿河🍃向东", token = "🍃"
        static let size = 12, depth = 8, count = 1
    }
    private func pixels(_ type: UTType = .png) throws -> Data {
        let bytes = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, Sample.count, nil))
        let context = try #require(CGContext(data: nil, width: Sample.size, height: Sample.size, bitsPerComponent: Sample.depth,
                                             bytesPerRow: .zero, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(dest, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(dest))
        return bytes as Data
    }

    private func fixture(_ body: (Library, NoteImage) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let lib = Library(id: UUID(), name: Sample.library, revision: UUID(), root: root, documents: [])
        try body(lib, NoteImage(bytes: pixels(), name: Sample.file))
    }

    @Test("剪贴板同时有文字和图片时粘贴图片，TIFF 转为 PNG，纯文字保持原有行为")
    func clipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString(Sample.file, forType: .string)
        #expect(try ImagePaste.read(board) == nil)
        board.setData(try pixels(.tiff), forType: .tiff)
        let image = try #require(try ImagePaste.read(board))
        #expect(image.name == ImagePaste.pngName)
        #expect(NoteImage.destination(image.markdown) == image.path)
        #expect(!image.markdown.contains(Sample.file))
        board.clearContents()
        board.setData(Data(Sample.file.utf8), forType: .png)
        #expect(throws: Problem.self) { try ImagePaste.read(board) }
    }

    @Test("访达复制的图片采用原始文件字节，原件移走后仍能保存")
    func fileURL() throws {
        try fixture { lib, image in
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let url = lib.root.appending(path: Sample.file)
            try image.bytes.write(to: url)
            try #require(board.writeObjects([url as NSURL]))
            let copy = try #require(try ImagePaste.read(board))
            try FileManager.default.removeItem(at: url)
            #expect(copy == image && !copy.markdown.contains(lib.root.path))
        }
    }

    @Test("按 UTF-16 选区插入独立图片段落，光标回到正文，拒绝截断字符、越界及超限输入")
    func range() throws {
        try fixture { _, image in
            let text = Sample.content
            let token = (text as NSString).range(of: Sample.token)
            let edit = try ImagePaste.edit(path: image.path, in: text, selection: token)
            let result = try edit.applying(to: text)
            #expect(result == text.replacingOccurrences(of: Sample.token, with: ImagePaste.gap + image.markdown + ImagePaste.gap))
            #expect((result as NSString).substring(from: edit.selection.location) == "向东")
            for bad in [NSRange(location: token.location + 1, length: .zero), NSRange(location: NSNotFound, length: .zero)] {
                #expect(throws: (any Error).self) { try ImagePaste.edit(path: image.path, in: text, selection: bad) }
            }
            let long = String(repeating: "字", count: Policy.maxNote)
            #expect(throws: (any Error).self) { try ImagePaste.edit(path: image.path, in: long, selection: NSRange()) }
        }
    }

    @Test("暂存、重新载入和撤销恢复只携带在用图片，重复链接不重复计数")
    func draft() throws {
        try fixture { lib, image in
            let document = IsleCore.Document(title: Sample.title, body: Sample.text)
            let tab = EditorSession(library: lib, document: document, files: [])
            try tab.rememberPaste(image)
            tab.input.body = [image.markdown, image.markdown].joined(separator: ImagePaste.gap)
            #expect(tab.attachmentCount == Sample.count && tab.input.pasted == [image])
            let snapshot = try tab.input.draft(id: tab.id, library: lib, original: document, existing: false)
            _ = try DraftStore.load(home: lib.root).saving(snapshot)
            let draft = try #require(try DraftStore.load(home: lib.root).items.first)
            let recovered = EditorSession(library: lib, document: document, files: [], recovered: draft)
            #expect(recovered.input.pasted == [image] && recovered.input.files.isEmpty)
            recovered.input.body = Sample.text
            #expect(recovered.input.pasted.isEmpty && recovered.attachmentCount == .zero)
            recovered.input.body = image.markdown
            #expect(recovered.input.pasted == [image])
            let clean = try recovered.input.independentDraft(in: lib)
            #expect(clean.pasted == [image] && clean.fileNames.isEmpty)
        }
    }

    @Test("只渲染当前文章持有的图片，代码示例保持为源码")
    func display() async throws {
        let image = try NoteImage(bytes: pixels(), name: Sample.file)
        let doc = IsleCore.Document(title: Sample.title, body: [image.markdown, "```md\n" + image.markdown + "\n```"].joined(separator: ImagePaste.gap))
        let lib = Library(id: UUID(), name: Sample.library, revision: UUID(), root: FileManager.default.temporaryDirectory,
                          documents: [doc])
        let page = ReadingPage(entry: Entry(library: lib, mode: .readOnly, doc: doc), sourceID: nil)
        let request = PictureRequest(doc, in: lib, pasted: [image])
        let set = await PictureSet.load(request, in: lib, pasted: [image])
        let rows = MarkdownPicture.reading(page, pictures: set)
        #expect(rows.count == Sample.count)
        #expect(MarkdownPicture.reading(page, pictures: .empty).isEmpty)
        let attributed = NSMutableAttributedString(string: page.text)
        try #require(rows.first).arrange(in: attributed)
        #expect(attributed.string == page.text)
    }

    @Test("在段落末尾粘图后继续输入时光标在独立新行，兼容回车换行")
    func cursorAfterPaste() throws {
        try fixture { _, image in
            for line in ["\n", "\r\n", "\r"] {
                for separator in ["", line, line + line] {
                    let initial = Sample.title + separator + Sample.text
                    let range = NSRange(location: Sample.title.utf16.count, length: .zero)
                    let edit = try ImagePaste.edit(path: image.path, in: initial, selection: range)
                    let inserted = try edit.applying(to: initial)
                    let continued = (inserted as NSString).replacingCharacters(in: edit.selection, with: Sample.content)
                    #expect(continued.hasSuffix(Sample.content + Sample.text))
                    #expect(NoteImage.referenced(in: continued) == [image.path])
                }
            }
        }
    }

    @Test("带图文章另存时只复制正文使用的原图，卸载或换库不会将链接另存成无图笔记")
    func independent() throws {
        try fixture { library, image in
            let folder = library.root.appending(path: Sample.library)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let initial = try LibraryStore.create(at: folder, name: Sample.library)
            let original = IsleCore.Document(title: Sample.title, body: image.markdown)
            let updated = try LibraryStore.save(original, in: initial, images: [image])
            let doc = try #require(updated.documents.first)
            let state = EditorInput(library: updated, original: doc, files: [], recovered: nil, asCopy: false)
            let draft = try state.draft(id: UUID(), library: updated, original: doc, existing: true)
            let ready = try draft.preparingCopy(from: updated)
            #expect(ready.pasted == [image] && draft.pasted == nil)
            #expect(throws: Problem.self) { try draft.preparingCopy(from: library) }
            #expect(throws: Problem.self) { try draft.preparingCopy(from: nil) }
            let copy = IsleCore.Document(title: Sample.content, body: doc.body)
            #expect(throws: Problem.self) { try LibraryStore.save(copy, in: updated) }
            let result = try LibraryStore.save(copy, in: updated, images: ready.pasted ?? [])
            #expect(result.documents.first?.sources.first?.digest == image.digest)
        }
    }
}
