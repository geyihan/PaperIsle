import AppKit
import ImageIO
import UniformTypeIdentifiers
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("编辑器粘贴图片")
struct ImagePasteTests {
    private enum Sample {
        static let file = "路线.png", title = "路线", library = "散步手记", text = "散步记录"
        static let content = "沿河🍃向东", token = "🍃"
        static let size = 12, depth = 8, count = 1
        static let area = "旧城", branch = "河岸", renamed = "新城", revised = "步道"
        static let assets = ".assets", wiki = "Wiki", markdown = ".md"
        static let parent = "../", imagePrefix = "/image-"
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

    @Test("原位拖动只移动独立图片行，拒绝代码块和表格内部")
    func movePicture() throws {
        let image = try NoteImage(bytes: pixels(), name: Sample.file)
        let markup = try NoteImage.resizing(image.markdown, to: 320)
        let table = "| 项目 |\r\n| --- |\r\n| 阅读 |"
        let text = ["前言", markup, "中间文字", "", table, "", "~~~go", "main()", "~~~"].joined(separator: "\r\n")
        let range = (text as NSString).range(of: markup)
        let change = try #require(try PictureEditing.move(in: text, range: range, before: text.utf16.count))
        let output = try change.applying(to: text)
        #expect(output.hasSuffix("~~~\r\n" + markup))
        #expect(output.hasPrefix("前言\r\n中间文字"))
        #expect(try MarkdownTable.parse(output).count == 1)
        for target in ["main()", "| --- |"] {
            let offset = (text as NSString).range(of: target).location
            #expect(throws: (any Error).self) { try PictureEditing.move(in: text, range: range, before: offset) }
        }
        #expect(try PictureEditing.move(in: text, range: range, before: range.location) == nil)
    }

    @Test("拖入按 UTF-16 落点插入，拒绝路径文本、混合文件、失效菜单和非法宽度")
    func dropAndResize() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString(Sample.file, forType: .string)
        #expect(!PictureEditing.accepts(board))
        board.clearContents()
        board.setData(try pixels(), forType: .png)
        #expect(PictureEditing.accepts(board))
        let image = try #require(try ImagePaste.read(board))
        let before = "𠮷\r\n这里", after = "原文"
        let source = before + after
        let position = NSRange(location: before.utf16.count, length: .zero)
        let inserted = try ImagePaste.edit(path: image.path, in: source, selection: position).applying(to: source)
        #expect(inserted.hasPrefix(before) && inserted.hasSuffix(after))
        let range = (inserted as NSString).range(of: image.markdown)
        let revision = UUID()
        let request = PictureEditing.Request(revision: revision, range: range, width: 320)
        let result = try request.edit(in: inserted, revision: revision).applying(to: inserted)
        #expect(result.contains(#" "width=320")"#))
        #expect(throws: Problem.self) { try request.edit(in: inserted, revision: UUID()) }
        for invalid in [0, -1, NoteImage.widthRange.upperBound + 1, Int.max] {
            #expect(throws: Problem.self) { try NoteImage.resizing(image.markdown, to: invalid) }
        }
        #expect(throws: Problem.self) { try NoteImage.resizing("![alt](https://example.invalid/test.png)", to: 320) }
        board.clearContents()
        board.writeObjects([NSURL(fileURLWithPath: "/a.png"), NSURL(fileURLWithPath: "/b.png")])
        #expect(!PictureEditing.accepts(board))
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

    private func withArticle(hierarchical: Bool = true,
                             body: (URL, Library, LibraryFolder, LibraryFolder, NoteImage) async throws -> Void) async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let area = LibraryFolder(name: Sample.area)
        let branch = LibraryFolder(name: Sample.branch, parentID: area.id)
        let image = try NoteImage(bytes: pixels(), name: Sample.file)
        var library = try LibraryStore.create(at: home.appending(path: Sample.library), name: Sample.library,
                                              hierarchical: hierarchical)
        for folder in [area, branch] { library = try LibraryStore.organize(.create(folder), in: library) }
        let doc = IsleCore.Document(title: Sample.title, body: image.markdown, folderID: area.id)
        library = try LibraryStore.save(doc, in: library, images: [image])
        try await body(home, library, area, branch, image)
    }

    @Test("编辑保存选择留在原处，改上级目录时预览真实旧路径，再选择随文档移动")
    func retainThenRelocate() async throws {
        try await withArticle { home, library, area, branch, image in
            let saved = try #require(library.documents.first)
            let key = EntryKey(library: library.id, document: saved.id)
            let source = [Sample.wiki, area.name, saved.title + Sample.assets].joined(separator: "/")
            let nested = [Sample.wiki, area.name, branch.name].joined(separator: "/")
            var revised = saved
            revised.folderID = branch.id
            revised.title = Sample.revised + Sample.markdown
            let plan = LibraryLayoutPrompt.Change.save(revised, removing: [])
            let keep = try await plan.decision(in: library) { moves in
                #expect(moves.count == Sample.count)
                #expect(moves.first?.original == source)
                #expect(moves.first?.destination == nested + "/" + Sample.revised + Sample.assets)
                return .alertSecondButtonReturn
            }
            #expect(keep == .keep)
            let updated = try DocumentHistory.save(revised, in: library, imagePolicy: keep, at: home)
            let version = try #require(try DocumentHistory.list(key, at: home).records.first)
            #expect(try DocumentHistory.preview(version, for: key, at: home) == saved)
            let path = updated.root.appending(path: nested + "/" + revised.title)
            let markdown = try String(contentsOf: path, encoding: .utf8)
            #expect(markdown.removingPercentEncoding?.contains(Sample.parent + saved.title + Sample.assets + Sample.imagePrefix) == true)
            let rename = LibraryChange.rename(area.id, Sample.renamed)
            let target = [Sample.wiki, Sample.renamed, branch.name, Sample.revised + Sample.assets].joined(separator: "/")
            let move = try await LibraryLayoutPrompt.Change.organize(rename).decision(in: updated) { moves in
                #expect(moves.first?.original == source)
                #expect(moves.first?.destination == target)
                return .alertFirstButtonReturn
            }
            #expect(move == .move)
            let result = try OrganizationCommit.apply(rename, in: updated, editors: [], drafts: nil, imagePolicy: move)
            let folder = result.library.root.appending(path: target)
            let file = try #require(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
            #expect(try Data(contentsOf: file) == image.bytes)
            let live = try LibraryStore.load(at: library.root)
            #expect(live.documents.first?.body == saved.body)
            let restored = try DocumentHistory.restore(version, in: live, at: home)
            #expect(restored.documents.first?.folderID == branch.id)
            #expect(restored.documents.first?.title == saved.title)
            #expect(restored.documents.first?.body == saved.body)
        }
    }

    @Test("批量移动仅询问有正文配图的文章，取消和关闭弹窗均不提交")
    func cancelBatch() async throws {
        try await withArticle { home, library, _, branch, _ in
            let saved = try #require(library.documents.first)
            let plain = IsleCore.Document(title: Sample.text, body: Sample.content)
            let live = try LibraryStore.save(plain, in: library)
            let all = LibraryChange.moveDocuments([saved.id, plain.id], branch.id)
            let plan = LibraryLayoutPrompt.Change.organize(all)
            for response in [NSApplication.ModalResponse.alertThirdButtonReturn, .abort] {
                do {
                    _ = try await plan.decision(in: live) { moves in
                        #expect(moves.count == Sample.count)
                        return response
                    }
                    Issue.record("取消时不应返回写入策略")
                } catch is LibraryLayoutPrompt.Cancelled {}
            }
            #expect(try LibraryStore.load(at: live.root).revision == live.revision)
            let key = EntryKey(library: live.id, document: saved.id)
            #expect(try DocumentHistory.list(key, at: home).records.isEmpty)
            let source = try #require(saved.sources.first)
            var removed = saved
            removed.folderID = branch.id
            removed.body = Sample.text
            let actions: [LibraryLayoutPrompt.Change] = [
                .organize(.moveDocuments([plain.id], branch.id)), .organize(.addTags([saved.id], [Sample.title])),
                .save(saved, removing: []), .save(removed, removing: [source.id])
            ]
            for action in actions {
                _ = try await action.decision(in: live) { _ in
                    Issue.record("没有需要迁移的正文图片时不应弹窗")
                    return .abort
                }
            }
        }
    }

    @Test("旧库保留扁平目录，明确升级后才询问图片去向")
    func upgradeBeforePrompting() async throws {
        try await withArticle(hierarchical: false) { home, library, _, branch, _ in
            let saved = try #require(library.documents.first)
            let plan = LibraryLayoutPrompt.Change.organize(.moveDocuments([saved.id], branch.id))
            _ = try await plan.decision(in: library) { _ in
                Issue.record("旧版知识库不应弹窗")
                return .abort
            }
            let updated = try LibraryStore.upgradeLayout(in: library)
            #expect(updated.hierarchical && updated.documents == library.documents)
            let policy = try await plan.decision(in: updated) { _ in .alertSecondButtonReturn }
            #expect(policy == .keep)
            var moved = saved
            moved.folderID = branch.id
            let final = try DocumentHistory.save(moved, in: updated, imagePolicy: policy, at: home)
            let path = [Sample.wiki, Sample.area, branch.name, moved.title + Sample.markdown].joined(separator: "/")
            let text = try String(contentsOf: final.root.appending(path: path), encoding: .utf8)
            #expect(text.contains(Sample.parent))
        }
    }
}
