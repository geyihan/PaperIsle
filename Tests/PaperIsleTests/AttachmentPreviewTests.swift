import Foundation
import Testing
import ImageIO
import UniformTypeIdentifiers
import IsleCore
import IsleStorage
@testable import PaperIsle

struct AttachmentPreviewTests {
    @Test func noTextShowsPreviewAndOfficeLocationsRemainSearchable() throws {
        let picture = Source(name: "原件.PNG", digest: "show", segments: [])
        let sheet = Source(name: "研发.XLSX", digest: "search", segments: [
            .init(locator: "工作表 2 · 第 8 行", text: "负责人 李小明")
        ])
        func entry(_ sources: [Source]) -> Entry {
            let doc = Document(title: "示例", body: "", sources: sources)
            let library = Library(id: UUID(), name: "本机", revision: UUID(), root: FileManager.default.temporaryDirectory,
                                  documents: [doc])
            return Entry(library: library, mode: .editor, doc: doc)
        }
        let one = entry([picture])
        #expect(ReadingPage.initialSource(one, mark: nil, query: "") == picture.id)
        for id in [nil, picture.id] {
            let page = ReadingPage(entry: one, sourceID: id)
            let actions = page.runs.compactMap(\.link)
            #expect(actions.contains(.preview(picture.id)))
            #expect(!actions.contains(.summary))
            #expect(!page.text.contains("0 段"))
        }
        let several = entry([picture, sheet])
        #expect(ReadingPage.initialSource(several, mark: nil, query: "小明") == sheet.id)
        let page = ReadingPage(entry: several, sourceID: sheet.id)
        let range = try #require(ReadingMatches.find("小明", in: page.text).ranges.first)
        #expect(page.location(at: range.location) == sheet.segments.first?.locator)
    }

    @Test func scanAcceptsVerifiedImagesAndQuickLookGetsItsOwnReadOnlySnapshot() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        let bytes = NSMutableData()
        let context = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let dest = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(dest))
        let image = root.appending(path: "示例图.png")
        try (bytes as Data).write(to: image)
        try (bytes as Data).write(to: root.appending(path: "错误后缀.jpg"))
        let report = try ImportScan.scan([root])
        #expect(report.files.map(\.id.lastPathComponent) == [image.lastPathComponent])
        let scanned = try #require(report.files.first?.id)
        let inode = try fs.attributesOfItem(atPath: scanned.path)[.systemFileNumber] as? NSNumber
        let originalInode = try fs.attributesOfItem(atPath: image.path)[.systemFileNumber] as? NSNumber
        #expect(inode != nil && inode == originalInode)
        #expect(report.skips[.invalid] == 1)
        let base = try LibraryStore.create(at: root.appending(path: "资料"), name: "资料")
        let updated = try LibraryStore.importFiles(report.files.map(\.file), into: base)
        let source = try #require(updated.documents.first?.sources.first)
        let original = try LibraryStore.sourceURL(source, in: updated)
        var preview: AttachmentPreviewFile? = try AttachmentPreviewFile(source, in: updated)
        let url = try #require(preview?.url)
        #expect(url != original && url.pathExtension == image.pathExtension)
        #expect(try Data(contentsOf: url) == bytes as Data)
        let mode = try fs.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o400)
        preview = nil
        #expect(!fs.fileExists(atPath: url.path))
        try Data("已替换".utf8).write(to: original)
        #expect(throws: Problem.self) { try AttachmentPreviewFile(source, in: updated) }
        #expect(try Data(contentsOf: image) == bytes as Data)
    }
}
