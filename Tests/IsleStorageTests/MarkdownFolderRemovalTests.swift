import Foundation
import ImageIO
import IsleCore
@testable import IsleStorage
import Testing
import UniformTypeIdentifiers

@Suite("原生 Markdown 移除旧目录")
struct MarkdownFolderRemovalTests {
    private enum Sample {
        static let library = "练习库", folder = "行程", child = "地图", renamed = "线路"
        static let title = "山路", body = "山间小道", spare = "旁注.txt", backup = "回收"
        static let bytes = Data(body.utf8)
        static let image = "指路牌.png", side = 8, bits = 8, count = 1
    }

    private let fs = FileManager.default

    private func fixture(_ run: (Library, LibraryFolder, URL) throws -> Void) throws {
        let work = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: work) }
        let base = try LibraryStore.createMarkdown(at: work.appending(path: Sample.library), name: Sample.library)
        let folder = LibraryFolder(name: Sample.folder)
        let library = try LibraryStore.organize(.create(folder), in: base)
        try run(library, folder, base.root.appending(path: LibraryFormat.wiki).appending(path: folder.name))
    }

    private func picture() throws -> NoteImage {
        let data = NSMutableData()
        let out = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, Sample.count, nil))
        let pixels = try #require(CGContext(data: nil, width: Sample.side, height: Sample.side,
                                           bitsPerComponent: Sample.bits, bytesPerRow: .zero,
                                           space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(out, try #require(pixels.makeImage()), nil)
        try #require(CGImageDestinationFinalize(out))
        return try NoteImage(bytes: data as Data, name: Sample.image)
    }

    private func expectRejected(_ library: Library, reason: Problem, _ edit: () throws -> Library) throws {
        do {
            _ = try edit()
            Issue.record("旧目录仍有文件时移除了目录锚点")
        } catch let error as Problem {
            #expect(error.message == reason.message)
        }
        let opened = try LibraryStore.load(at: library.root)
        #expect(opened.pendingIdentities.isEmpty && opened.revision == library.revision)
        #expect(opened.folders == library.folders && opened.documents == library.documents)
    }

    @Test("未管理文件阻止移除目录，仍可在原处保存", arguments: [Sample.spare, MarkdownDisk.Rule.finder])
    func looseFile(name: String) throws {
        try fixture { library, folder, path in
            let file = path.appending(path: name)
            try Sample.bytes.write(to: file)
            try expectRejected(library, reason: MarkdownDisk.Rule.unmanagedContent) {
                try LibraryStore.organize(.removeEmpty(folder.id), in: library)
            }
            let note = Document(title: Sample.title, body: Sample.body, folderID: folder.id)
            let saved = try LibraryStore.save(note, in: library)
            #expect(saved.pendingIdentities.isEmpty && saved.documents.first?.body == Sample.body)
            #expect(try Data(contentsOf: file) == Sample.bytes)
        }
    }

    @Test("嵌套目录中的无关文件阻止改名及回收，移走后可正常回收还原")
    func nestedFile() throws {
        try fixture { library, folder, path in
            let child = LibraryFolder(name: Sample.child, parentID: folder.id)
            let tree = try LibraryStore.organize(.create(child), in: library)
            let note = Document(title: Sample.title, body: Sample.body, folderID: child.id)
            let saved = try LibraryStore.save(note, in: tree)
            let file = path.appending(path: child.name).appending(path: Sample.spare)
            try Sample.bytes.write(to: file)
            try expectRejected(saved, reason: MarkdownDisk.Rule.unmanagedContent) {
                try LibraryStore.organize(.rename(folder.id, Sample.renamed), in: saved)
            }
            let backup = library.root.deletingLastPathComponent().appending(path: Sample.backup)
            try expectRejected(saved, reason: MarkdownDisk.Rule.unmanagedContent) {
                try LibraryStore.removeFolder(folder.id, from: saved, backupAt: backup)
            }
            #expect(try Data(contentsOf: file) == Sample.bytes)
            try fs.removeItem(at: file)
            let removed = try LibraryStore.removeFolder(folder.id, from: saved, backupAt: backup)
            #expect(removed.pendingIdentities.isEmpty && removed.folders.isEmpty)
            #expect(!fs.fileExists(atPath: path.path))
            let restored = try LibraryStore.restoreFolder(from: backup, in: removed)
            #expect(restored.pendingIdentities.isEmpty && restored.folders == saved.folders)
            #expect(restored.documents.first?.body == Sample.body)
        }
    }

    @Test("改名时不能在将移除的目录保留配图，配图目录中的无关文件同样保留")
    func retainedImages() throws {
        try fixture { library, folder, path in
            let image = try picture()
            let note = Document(title: Sample.title, body: image.markdown, folderID: folder.id)
            let saved = try LibraryStore.save(note, in: library, images: [image])
            let rename = LibraryChange.rename(folder.id, Sample.renamed)
            try expectRejected(saved, reason: MarkdownDisk.Rule.retainedImages) {
                try LibraryStore.organize(rename, in: saved, imagePolicy: .keep)
            }
            let spare = path.appending(path: note.title + WikiLayout.assets).appending(path: Sample.spare)
            try Sample.bytes.write(to: spare)
            try expectRejected(saved, reason: MarkdownDisk.Rule.unmanagedContent) {
                try LibraryStore.organize(rename, in: saved, imagePolicy: .move)
            }
            #expect(try Data(contentsOf: spare) == Sample.bytes)
            try fs.removeItem(at: spare)
            let moved = try LibraryStore.organize(rename, in: saved, imagePolicy: .move)
            #expect(moved.pendingIdentities.isEmpty && !fs.fileExists(atPath: path.path))
            let kept = try LibraryStore.organize(.moveDocuments([note.id], nil), in: moved, imagePolicy: .keep)
            let reopened = try LibraryStore.load(at: kept.root)
            #expect(reopened.pendingIdentities.isEmpty && reopened.documents.first?.body == image.markdown)
            try expectRejected(reopened, reason: MarkdownDisk.Rule.retainedImages) {
                try LibraryStore.organize(.removeEmpty(folder.id), in: reopened)
            }
        }
    }

    @Test("校验前新增的无关文件阻止提交并恢复原目录锚点")
    func lateArrival() throws {
        try fixture { library, folder, path in
            let file = path.appending(path: Sample.spare)
            let parent = LibraryFormat.wiki + MarkdownPolicy.separator + folder.name
            let anchor = parent + MarkdownPolicy.separator + MarkdownPolicy.anchor
            try LibraryFiles.inspectRoot(library.root) { fd in
                let transaction = try WikiFileTransaction(rootFD: fd, native: true)
                try transaction.prepareFolderRemoval([parent], withdrawing: [anchor])
                try transaction.withdraw(anchor, digest: LibraryFormat.sha(Data(folder.id.uuidString.utf8)))
                try Sample.bytes.write(to: file)
                #expect(throws: Problem.self) { try transaction.verify() }
            }
            #expect(try Data(contentsOf: file) == Sample.bytes)
            let opened = try LibraryStore.load(at: library.root)
            #expect(opened.pendingIdentities.isEmpty && opened.folders == library.folders)
        }
    }
}
