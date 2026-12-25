import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import IsleCore
@testable import IsleStorage

@Suite("分层 Markdown 与随文图片")
struct WikiLayoutTests {
    private enum Sample {
        static let library = "游记", title = "溪谷 1", file = title + ".md", assets = title + ".assets"
        static let parent = "自然", child = "路线", renamed = "步行", other = "湖边"
        static let wiki = LibraryFormat.wiki, root = wiki + "/" + parent, nested = root + "/" + child
        static let photo = "小桥.png", side = 8, bits = 8, count = 1
        static let foreign = Data("外部编辑，保留原样".utf8)
        static let newline = "\r\n", marker = "![\(NoteImage.label)]("
        static let inline = "![外部](https://example.invalid/pic.png)"
        static let escaped = "%20", slash = "/"
        static let archive = "历史", backup = "备份", trash = "回收", copy = "副本", restored = "还原"
    }

    private let fs = FileManager.default
    private let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let parent = LibraryFolder(name: Sample.parent)

    private func fixture(hierarchical: Bool = true, _ test: (Library, Document, NoteImage, UUID) throws -> Void) throws {
        try fs.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: temp) }
        let data = NSMutableData()
        let out = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, Sample.count, nil))
        let context = try #require(CGContext(data: nil, width: Sample.side, height: Sample.side, bitsPerComponent: Sample.bits,
                                             bytesPerRow: .zero, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(out, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(out))
        let image = try NoteImage(bytes: data as Data, name: Sample.photo)
        let base = try LibraryStore.create(at: temp.appending(path: Sample.library), name: Sample.library,
                                           hierarchical: hierarchical)
        let folder = LibraryFolder(name: Sample.child, parentID: parent.id)
        let top = try LibraryStore.organize(.create(parent), in: base)
        let tree = try LibraryStore.organize(.create(folder), in: top)
        let note = Document(title: Sample.file, body: image.markdown, folderID: parent.id)
        let saved = try LibraryStore.save(note, in: tree, images: [image])
        let loaded = try LibraryStore.load(at: saved.root)
        try test(loaded, #require(loaded.documents.first), image, folder.id)
    }

    private func manifest(_ library: Library) throws -> Data {
        try Data(contentsOf: library.root.appending(path: Policy.manifest))
    }

    /// Follow the actual Markdown as a reader on another machine would, without the catalog.
    @discardableResult
    private func check(_ library: Library, _ folder: String, _ image: NoteImage, title: String = Sample.title,
                       assets: String? = nil) throws -> URL {
        let url = library.root.appending(path: folder).appending(path: title + ".md")
        let text = try String(contentsOf: url, encoding: .utf8)
        let row = try #require(text.split(whereSeparator: \.isNewline).first { $0.hasPrefix(Sample.marker) })
        try #require(row.hasSuffix(")"))
        let raw = String(row.dropFirst(Sample.marker.count).dropLast())
        let target = try #require(raw.removingPercentEncoding)
        #expect(!target.hasPrefix(Sample.slash) && !text.contains(temp.path))
        if title.contains(" ") { #expect(raw.contains(Sample.escaped)) }
        let result = url.deletingLastPathComponent().appending(path: target).standardizedFileURL
        let expected = library.root.appending(path: assets ?? folder + Sample.slash + title + ".assets")
        #expect(result.deletingLastPathComponent().path == expected.path)
        #expect(try Data(contentsOf: result) == image.bytes)
        return result
    }

    @Test("旧库仅在明确整理后分层，保留 ID、正文与空目录，清理旧文件且拒绝过期写入")
    func upgrade() throws {
        try fixture(hierarchical: false) { old, note, image, child in
            let wiki = old.root.appending(path: Sample.wiki)
            let legacy = try #require(try fs.contentsOfDirectory(at: wiki, includingPropertiesForKeys: nil).first)
            #expect(!old.hierarchical && legacy.pathExtension == LibraryFormat.markdownExtension)
            let proposal = LibraryChange.moveDocuments([note.id], child)
            #expect(try LibraryStore.imageMoves(proposal, in: old).isEmpty)
            let updated = try LibraryStore.upgradeLayout(in: old)
            let reopened = try LibraryStore.load(at: updated.root)
            #expect(reopened.hierarchical && updated.hierarchical)
            #expect(reopened.id == old.id && reopened.revision != old.revision)
            #expect(reopened.documents == old.documents && reopened.folders == old.folders)
            #expect(try LibraryStore.usage(of: reopened).schema == Policy.hierarchicalSchema)
            #expect(try fs.contentsOfDirectory(atPath: wiki.path) == [Sample.parent])
            #expect(!fs.fileExists(atPath: legacy.path))
            #expect(try fs.contentsOfDirectory(atPath: updated.root.appending(path: Sample.nested).path).isEmpty)
            try check(reopened, Sample.root, image)
            #expect(throws: Problem.self) { try LibraryStore.organize(proposal, in: old) }
            #expect(try LibraryStore.load(at: old.root).revision == reopened.revision)
        }
    }

    @Test("带宽度的图片跟着文章移动、保留原位置和重开，原件不缩放", arguments: [ImageMovePolicy.keep, .move])
    func pictureWidthAfterMoving(policy: ImageMovePolicy) throws {
        try fixture { library, note, image, child in
            var changed = note
            changed.body = try NoteImage.resizing(image.markdown, to: 320)
            let saved = try LibraryStore.save(changed, in: library)
            let change = LibraryChange.moveDocuments([note.id], child)
            let moved = try LibraryStore.organize(change, in: saved, imagePolicy: policy)
            let opened = try LibraryStore.load(at: moved.root)
            let file = opened.root.appending(path: Sample.nested).appending(path: Sample.file)
            let text = try String(contentsOf: file, encoding: .utf8)
            let row = try #require(text.split(whereSeparator: \.isNewline).first { $0.hasPrefix(Sample.marker) })
            let relative = try #require(NoteImage.destination(String(row), matches: { _ in true })?.removingPercentEncoding)
            #expect(NoteImage.displayWidth(in: String(row)) == 320)
            #expect(try Data(contentsOf: file.deletingLastPathComponent().appending(path: relative)) == image.bytes)
            #expect(opened.documents.first?.body == changed.body)
        }
    }

    @Test("仅移动文章后保留原图路径，再从编辑器改名并带图移动，预览与落盘一致")
    func keepThenMove() throws {
        try fixture { library, note, image, child in
            let origin = Sample.root + Sample.slash + Sample.assets
            let candidate = Sample.nested + Sample.slash + Sample.assets
            let change = LibraryChange.moveDocuments([note.id], child)
            let initial = try manifest(library)
            let preview = try LibraryStore.imageMoves(change, in: library)
            #expect(preview == [ImageMovePreview(original: origin, destination: candidate)])
            #expect(try manifest(library) == initial)
            let kept = try LibraryStore.organize(change, in: library, imagePolicy: .keep)
            let original = try check(kept, Sample.nested, image, assets: origin)
            #expect(!fs.fileExists(atPath: library.root.appending(path: candidate).path))
            #expect(!fs.fileExists(atPath: library.root.appending(path: Sample.root).appending(path: Sample.file).path))
            let reopened = try LibraryStore.load(at: kept.root)
            var edit = try #require(reopened.documents.first)
            #expect(edit.body == image.markdown)
            edit.title = Sample.other
            edit.body += Sample.newline + Sample.renamed
            let move = try LibraryStore.imageMoves(edit, in: reopened)
            let destination = Sample.nested + Sample.slash + Sample.other + ".assets"
            #expect(move == [ImageMovePreview(original: origin, destination: destination)])
            let updated = try LibraryStore.save(edit, in: reopened, imagePolicy: .move)
            try check(updated, Sample.nested, image, title: edit.title)
            #expect(!fs.fileExists(atPath: original.path))
            #expect(try LibraryStore.load(at: updated.root).documents.first?.body == edit.body)
        }
    }

    @Test("编辑器只改位置时遵守保留原图选择，不为标签或删除末图弹窗")
    func editorMove() throws {
        try fixture { library, note, image, child in
            var edit = note
            edit.folderID = child
            #expect(try LibraryStore.imageMoves(edit, in: library).count == Sample.count)
            let kept = try LibraryStore.save(edit, in: library, imagePolicy: .keep)
            try check(kept, Sample.nested, image, assets: Sample.root + Sample.slash + Sample.assets)
            let tags = LibraryChange.addTags([note.id], [Sample.renamed])
            #expect(try LibraryStore.imageMoves(tags, in: kept).isEmpty)
            let tagged = try LibraryStore.organize(tags, in: kept)
            let old = try check(tagged, Sample.nested, image, assets: Sample.root + Sample.slash + Sample.assets)
            var plain = try #require(tagged.documents.first)
            plain.body = Sample.inline
            plain.title = Sample.other
            let source = try #require(plain.sources.first)
            #expect(try LibraryStore.imageMoves(plain, in: tagged, removing: [source.id]).isEmpty)
            let result = try LibraryStore.save(plain, in: tagged, removing: [source.id])
            #expect(!fs.fileExists(atPath: old.path))
            #expect(try LibraryStore.load(at: result.root).documents.first?.body == Sample.inline)
        }
    }

    @Test("父目录改名影响所有后代，重复图片只复制一次，代码与外链不改写，成对复制可导入")
    func subtreeAndPortableRoundTrip() throws {
        try fixture { library, note, image, child in
            var edit = note
            edit.folderID = child
            let code = ["```md", image.markdown, "```", Sample.inline].joined(separator: Sample.newline)
            edit.body = [image.markdown, image.markdown, code].joined(separator: Sample.newline)
            let saved = try LibraryStore.save(edit, in: library, imagePolicy: .move)
            let proposal = LibraryChange.rename(parent.id, Sample.renamed)
            let renamed = [Sample.wiki, Sample.renamed, Sample.child].joined(separator: Sample.slash)
            let move = try LibraryStore.imageMoves(proposal, in: saved)
            #expect(move == [ImageMovePreview(original: Sample.nested + Sample.slash + Sample.assets,
                                               destination: renamed + Sample.slash + Sample.assets)])
            let result = try LibraryStore.organize(proposal, in: saved, imagePolicy: .move)
            let asset = try check(result, renamed, image)
            #expect(!fs.fileExists(atPath: result.root.appending(path: Sample.root).path))
            let source = result.root.appending(path: renamed)
            let markdown = temp.appending(path: Sample.file)
            let pictures = temp.appending(path: Sample.assets)
            try fs.copyItem(at: source.appending(path: Sample.file), to: markdown)
            try fs.copyItem(at: asset.deletingLastPathComponent(), to: pictures)
            let portable = try String(contentsOf: markdown, encoding: .utf8)
            #expect(portable.hasSuffix(code))
            #expect(try fs.contentsOfDirectory(atPath: pictures.path) == [asset.lastPathComponent])
            try fs.removeItem(at: result.root)
            let other = try LibraryStore.create(at: temp.appending(path: Sample.other), name: Sample.other,
                                                hierarchical: true)
            let inputs = [ImportFile(url: markdown), ImportFile(url: pictures.appending(path: asset.lastPathComponent),
                                                                 folders: [Sample.assets])]
            let next = try LibraryStore.importFiles(inputs, into: other, collectPictures: true)
            #expect(next.documents.count == Sample.count)
            #expect(next.documents.first?.body.contains(image.markdown) == true)
            try check(next, Sample.wiki, image)
        }
    }

    @Test("文件名冲突不抢占原文，删除一个同名文档不改变另一个名称或共用原件")
    func duplicateNames() throws {
        try fixture { library, note, image, _ in
            let second = Document(title: Sample.title, body: image.markdown + Sample.newline + Sample.other,
                                  folderID: note.folderID)
            let saved = try LibraryStore.save(second, in: library, images: [image])
            let folder = saved.root.appending(path: Sample.root)
            let duplicate = Sample.title + " (2)"
            try check(saved, Sample.root, image, title: duplicate)
            let text = try String(contentsOf: folder.appending(path: Sample.file), encoding: .utf8)
            #expect(!text.contains(Sample.other))
            let removed = try LibraryStore.remove(note, from: saved, backupAt: temp.appending(path: Sample.trash))
            let remaining = try LibraryStore.load(at: removed.root)
            try check(remaining, Sample.root, image, title: duplicate)
            #expect(!fs.fileExists(atPath: folder.appending(path: Sample.file).path))
            #expect(remaining.documents.map(\.id) == [second.id])
        }
    }

    @Test("已存在同名 Markdown 或图片目录链接时移动失败，原文、清单与外部文件保持不变")
    func collision() throws {
        try fixture { library, note, image, child in
            let move = LibraryChange.moveDocuments([note.id], child)
            let old = try manifest(library)
            let folder = library.root.appending(path: Sample.nested)
            let blocker = folder.appending(path: Sample.file)
            try Sample.foreign.write(to: blocker)
            #expect(throws: Problem.self) { try LibraryStore.organize(move, in: library) }
            #expect(try Data(contentsOf: blocker) == Sample.foreign)
            #expect(try manifest(library) == old)
            #expect(try fs.contentsOfDirectory(atPath: folder.path) == [Sample.file])
            try fs.removeItem(at: blocker)
            let outside = temp.appending(path: Sample.other)
            try fs.createDirectory(at: outside, withIntermediateDirectories: false)
            try fs.createSymbolicLink(at: folder.appending(path: Sample.assets), withDestinationURL: outside)
            #expect(throws: Problem.self) { try LibraryStore.organize(move, in: library) }
            #expect(try fs.contentsOfDirectory(atPath: outside.path).isEmpty)
            #expect(try fs.contentsOfDirectory(atPath: folder.path) == [Sample.assets])
            #expect(try manifest(library) == old)
            try check(library, Sample.root, image)
        }
    }

    @Test("移动前拦截 Finder 中编辑过的文章和配图，保留外部字节与原清单")
    func externalChanges() throws {
        try fixture { library, note, image, child in
            let markdown = library.root.appending(path: Sample.root).appending(path: Sample.file)
            let asset = try check(library, Sample.root, image)
            let prior = try manifest(library)
            for file in [markdown, asset] {
                let bytes = try Data(contentsOf: file)
                try Sample.foreign.write(to: file)
                #expect(throws: Problem.self) {
                    try LibraryStore.organize(.moveDocuments([note.id], child), in: library)
                }
                #expect(try Data(contentsOf: file) == Sample.foreign)
                #expect(try manifest(library) == prior)
                try bytes.write(to: file)
            }
            #expect(try LibraryStore.load(at: library.root).documents == library.documents)
        }
    }

    @Test("整库备份恢复保留图片原位选择，历史选集独立可读，文章及目录回收后可以恢复")
    func recovery() throws {
        try fixture { library, note, image, child in
            let saved = try LibraryStore.organize(.moveDocuments([note.id], child), in: library, imagePolicy: .keep)
            let backup = temp.appending(path: Sample.backup)
            _ = try LibraryBackup.create(saved, at: backup)
            let archive = try LibraryStore.export(saved, to: temp.appending(path: Sample.archive), including: [note.id])
            #expect(!archive.hierarchical)
            let copy = try LibraryStore.export(saved, to: temp.appending(path: Sample.copy))
            try fs.removeItem(at: saved.root)
            #expect(try LibraryStore.load(at: archive.root).documents == saved.documents)
            let restored = try LibraryBackup.inspect(at: backup).restore(at: temp.appending(path: Sample.restored))
            for item in [copy, restored] {
                let opened = try LibraryStore.load(at: item.root)
                #expect(item.hierarchical && opened.hierarchical)
                #expect(opened.documents == saved.documents)
                try check(opened, Sample.nested, image, assets: Sample.root + Sample.slash + Sample.assets)
            }
            let trash = temp.appending(path: Sample.trash)
            let removed = try LibraryStore.remove(#require(restored.documents.first), from: restored, backupAt: trash)
            #expect(try LibraryStore.load(at: removed.root).documents.isEmpty)
            let broughtBack = try LibraryStore.restore(from: trash, in: removed)
            try check(broughtBack, Sample.nested, image)
            let branch = temp.appending(path: Sample.renamed)
            let empty = try LibraryStore.removeFolder(parent.id, from: broughtBack, backupAt: branch)
            #expect(try LibraryStore.load(at: empty.root).folders.isEmpty)
            let result = try LibraryStore.restoreFolder(from: branch, in: empty)
            try check(result, Sample.nested, image)
        }
    }

    @Test("只有单份 Markdown 原件的旧文章整理后保留全文、换行和可读路径，打开与备份用量一致")
    func completeOriginal() throws {
        try fixture(hierarchical: false) { library, _, _, child in
            let text = Data((0...Policy.pointsPerSource).map { Sample.other + String($0) }
                .joined(separator: Sample.newline).utf8)
            let name = Sample.other + "." + LibraryFormat.markdownExtension
            let url = temp.appending(path: name)
            try text.write(to: url)
            let imported = try LibraryStore.importFiles([ImportFile(url: url)], into: library, folderID: child)
            let updated = try LibraryStore.upgradeLayout(in: imported)
            let output = updated.root.appending(path: Sample.nested).appending(path: name)
            #expect(try Data(contentsOf: output) == text)
            let preview = try #require(try LibraryOpening.inspect(updated.root, download: false))
            let reopened = try preview.confirmed(writable: true).library
            #expect(reopened.hierarchical && reopened.documents == imported.documents)
            let live = try LibraryStore.usage(of: reopened)
            let checked = try LibraryStore.inspectBackupSource(reopened).usage
            #expect(checked.wikiBytes == live.wikiBytes && live.wikiBytes > text.count)
            #expect(try LibraryAudit.inspect(at: reopened.root).findings.isEmpty)
        }
    }

    @Test("旧库整理碰到已有路径时撤销新增文件，保留原件和外部同名文档")
    func upgradeRollback() throws {
        try fixture(hierarchical: false) { library, _, image, _ in
            let directory = library.root.appending(path: Sample.root)
            try fs.createDirectory(at: directory, withIntermediateDirectories: false)
            let foreign = directory.appending(path: Sample.file)
            try Sample.foreign.write(to: foreign)
            let before = try manifest(library)
            #expect(throws: Problem.self) { try LibraryStore.upgradeLayout(in: library) }
            #expect(try manifest(library) == before)
            #expect(try Data(contentsOf: foreign) == Sample.foreign)
            #expect(try fs.contentsOfDirectory(atPath: directory.path) == [Sample.file])
            let originals = library.root.appending(path: Policy.originals)
            #expect(try fs.contentsOfDirectory(atPath: originals.path).count == Sample.count)
            #expect(try LibraryStore.load(at: library.root).documents.first?.body == image.markdown)
        }
    }

    @Test("模拟交换后清单提交前的进程中断，只允许读取和独立恢复经过校验的旧版本")
    func interruptedReplacement() throws {
        try fixture { library, _, image, _ in
            let relative = Sample.root + Sample.slash + Sample.file
            let file = library.root.appending(path: relative)
            let saved = try Data(contentsOf: file)
            let name = WikiFileTransaction.recoveryName(relative, previous: LibraryFormat.sha(saved),
                                                        installed: LibraryFormat.sha(Sample.foreign))
            let rollback = file.deletingLastPathComponent().appending(path: name)
            try fs.moveItem(at: file, to: rollback)
            try Sample.foreign.write(to: file)
            let opening = try #require(try LibraryOpening.inspect(library.root, download: false))
            #expect(opening.readOnlyReason != nil)
            #expect(try LibraryAudit.inspect(at: library.root).findings.count == Sample.count)
            #expect(opening.library.documents == library.documents)
            #expect(throws: Problem.self) {
                try LibraryStore.organize(.rename(parent.id, Sample.other), in: library)
            }
            let copy = try LibraryStore.export(library, to: temp.appending(path: Sample.copy))
            try check(copy, Sample.root, image)
            #expect(try Data(contentsOf: file) == Sample.foreign)
            #expect(try Data(contentsOf: rollback) == saved)
            try Sample.foreign.write(to: rollback)
            #expect(throws: Problem.self) { try LibraryStore.load(at: library.root) }
        }
    }

    @Test("拒绝篡改保留目录，避免通过清单读取根目录之外的任何文件")
    func rejectTraversal() throws {
        try fixture { library, note, _, _ in
            var model = try LibraryFormat.Manifest.validated(manifest(library))
            let invalid = WikiSlot(ordinal: WikiLayout.ordinals.lowerBound, retained: ["..", Sample.assets])
            model.wikiSlots = [note.id.uuidString: invalid]
            try model.encoded().write(to: library.root.appending(path: Policy.manifest))
            #expect(throws: Problem.self) { try LibraryStore.load(at: library.root) }
        }
    }
}
