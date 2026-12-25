import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import IsleCore
@testable import IsleStorage

struct ScanPDFTests {
    private let manager = FileManager.default

    private func fixture(_ work: (URL, Library, URL) throws -> Void) throws {
        let base = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: base) }
        let library = try LibraryStore.create(at: base.appending(path: "测试库"), name: "扫描件")
        let original = try pdf(base, name: "扫描.PDF")
        try work(base, library, original)
    }

    /// A raster-only first page and an optional, separate page of selectable text.
    private enum Security { case none, owner, reader }

    private func pdf(_ base: URL, name: String, pages: Int = 1, textPage: Int? = nil,
                     security: Security = .none, width: CGFloat = 300) throws -> URL {
        let url = base.appending(path: name)
        var media = CGRect(x: 0, y: 0, width: width, height: 300)
        var passwords = [String: String]()
        if security != .none { passwords[kCGPDFContextOwnerPassword as String] = "test-owner" }
        if security == .reader { passwords[kCGPDFContextUserPassword as String] = "test-reader" }
        let options: CFDictionary? = passwords.isEmpty ? nil : passwords as CFDictionary
        let target = try #require(CGContext(url as CFURL, mediaBox: &media, options))
        let pixels = try #require(CGContext(data: nil, width: 48, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        pixels.setFillColor(red: 0.5, green: 0.3, blue: 0.2, alpha: 1)
        pixels.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        let image = try #require(pixels.makeImage())
        for index in 0..<pages {
            target.beginPDFPage(nil)
            if index == 0 { target.draw(image, in: media) }
            if index == textPage {
                target.textPosition = CGPoint(x: 10, y: 100)
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "PageText")), target)
            }
            target.endPDFPage()
        }
        target.closePDF()
        return url
    }

    @Test func rasterOnlyPDFRetainsOriginalWithoutInventedText() throws {
        try fixture { _, initial, url in
            let bytes = try Data(contentsOf: url)
            #expect(try LibraryStore.inspectImport(url) == bytes.count)
            let digest = try LibraryStore.importDigest(url)
            let item = ImportFile(url: url, expectedDigest: digest)
            let saved = try LibraryStore.importFiles([item, item], into: initial)
            let loaded = try LibraryStore.load(at: saved.root)
            #expect(loaded.documents == saved.documents)
            #expect(loaded.documents.count == 1)
            let source = try #require(loaded.documents.first?.sources.first)
            #expect(source.digest == digest)
            #expect(source.segments.isEmpty)
            #expect(try LibraryStore.usage(of: saved).schema == Policy.scanSchema)
            let path = try LibraryStore.sourceURL(source, in: loaded)
            #expect(try LibraryStore.attachmentPreviewBytes(at: path, for: source) == bytes)
            let manifest = try LibraryFormat.Manifest.validated(Data(contentsOf: saved.root.appending(path: Policy.manifest)))
            #expect(manifest.hasImageOnlyPDF)
            let first = try #require(manifest.documents.first)
            let linked = try String(contentsOf: saved.root.appending(path: first.path), encoding: .utf8)
            #expect(linked.contains(source.name))
            #expect(!linked.contains("第 1 页"))
            let audit = try LibraryAudit.inspect(at: saved.root)
            #expect(audit.findings.isEmpty && audit.originals == 1)
        }
    }

    @Test func mixedPDFUsesOriginalPageNumbersAndStillSupportsLegacyReaders() throws {
        try fixture { base, initial, scan in
            let mixed = try pdf(base, name: "混合.pdf", pages: 3, textPage: 1)
            let note = Document(title: "混合原件", body: "")
            let saved = try LibraryStore.save(note, in: initial, importing: [mixed])
            let parts = try #require(saved.documents.first?.sources.first?.segments)
            #expect(parts.count == 1)
            #expect(parts.first?.locator == "第 2 页")
            #expect(parts.first?.text.contains("PageText") == true)
            #expect(try LibraryStore.usage(of: saved).schema == Policy.schema)
            let exported = try LibraryStore.exportLegacy(saved, to: base.appending(path: "旧版"))
            #expect(try LibraryStore.load(at: exported.root).documents == saved.documents)
            let both = try LibraryStore.save(.init(title: "影像", body: ""), in: saved, importing: [scan])
            let failure = base.appending(path: "含扫描件")
            #expect(throws: Problem.self) { try LibraryStore.exportLegacy(both, to: failure) }
            #expect(!manager.fileExists(atPath: failure.path))
            let selected = try LibraryStore.export(both, to: base.appending(path: "仅混合"), including: [note.id])
            #expect(try LibraryStore.usage(of: selected).schema == Policy.schema)
            #expect(try LibraryStore.load(at: selected.root).documents == saved.documents)
        }
    }

    @Test func scanSurvivesDocumentAndFolderRecoveryAndKeepsSchemaAfterRemoval() throws {
        try fixture { base, initial, scan in
            let folder = LibraryFolder(name: "子目录")
            let source = try LibraryStore.organize(.create(folder), in: initial)
            let saved = try LibraryStore.importFiles([.init(url: scan)], into: source, folderID: folder.id)
            let doc = try #require(saved.documents.first)
            let trash = base.appending(path: "单篇")
            let reduced = try LibraryStore.remove(doc, from: saved, backupAt: trash)
            #expect(try LibraryStore.usage(of: reduced).schema == Policy.scanSchema)
            let restored = try LibraryStore.restore(from: trash, in: reduced)
            #expect(restored.documents == saved.documents)
            let tree = base.appending(path: "整个目录")
            let empty = try LibraryStore.removeFolder(folder.id, from: restored, backupAt: tree)
            let reopened = try LibraryStore.restoreFolder(from: tree, in: empty)
            #expect(try LibraryStore.load(at: reopened.root).documents == saved.documents)
            #expect(reopened.folders == saved.folders)
            let src = try #require(doc.sources.first)
            var edited = doc
            edited.body = "保留说明"
            let detached = try LibraryStore.save(edited, in: reopened, removing: [src.id])
            #expect(try LibraryStore.usage(of: detached).schema == Policy.scanSchema)
            let legacy = try LibraryStore.exportLegacy(detached, to: base.appending(path: "兼容副本"))
            #expect(try LibraryStore.usage(of: legacy).schema == Policy.schema)
        }
    }

    @Test func fullBackupAndPublicationPreserveScansAndSharedOriginal() throws {
        try fixture { base, initial, url in
            let one = try LibraryStore.importFiles([.init(url: url)], into: initial)
            let both = try LibraryStore.save(.init(title: "另一篇", body: "复用"), in: one, importing: [url])
            #expect(try LibraryStore.usage(of: both).originals.count == 1)
            let archive = try LibraryBackup.create(both, at: base.appending(path: "备份"))
            #expect(archive.usage.schema == Policy.scanSchema)
            let recovered = try LibraryBackup.inspect(at: archive.root).restore(at: base.appending(path: "恢复"))
            #expect(recovered.documents == both.documents)
            let destination = base.appending(path: "发布")
            try manager.createDirectory(at: destination, withIntermediateDirectories: false)
            let plan = try LibraryStore.planPublication(both, folderID: nil, to: destination,
                                                        targetID: UUID(), expectedRevision: nil)
            let copy = try LibraryStore.publish(plan)
            #expect(try LibraryStore.load(at: copy.root).documents == both.documents)
            #expect(try LibraryStore.usage(of: copy).schema == Policy.scanSchema)
        }
    }

    @Test func strippedOrForgedLayerFlagsCannotSilentlyDowngradeAFile() throws {
        try fixture { _, initial, scan in
            let saved = try LibraryStore.importFiles([.init(url: scan)], into: initial)
            let url = saved.root.appending(path: Policy.manifest)
            let bytes = try Data(contentsOf: url)
            var raw = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            raw["schema"] = Policy.attachmentSchema
            #expect(throws: Problem.self) { try LibraryFormat.Manifest.validated(JSONSerialization.data(withJSONObject: raw)) }
            var pages = try #require(raw["documents"] as? [[String: Any]])
            var files = try #require(pages[0]["sources"] as? [[String: Any]])
            files[0]["imageOnlyPDF"] = false
            pages[0]["sources"] = files
            raw["documents"] = pages
            #expect(throws: Problem.self) { try LibraryFormat.Manifest.validated(JSONSerialization.data(withJSONObject: raw)) }
            files[0].removeValue(forKey: "imageOnlyPDF")
            pages[0]["sources"] = files
            raw["documents"] = pages
            try JSONSerialization.data(withJSONObject: raw).write(to: url, options: .atomic)
            #expect(throws: Problem.self) { try LibraryStore.load(at: saved.root) }
            let audit = try LibraryAudit.inspect(at: saved.root)
            #expect(audit.findings.count == 1 && audit.findings.first?.reason == .original)
        }
    }

    @Test func invalidEncryptedOversizedAndEmptyTextAreRejectedBeforeCommit() throws {
        try fixture { base, initial, scan in
            let encrypted = try pdf(base, name: "加密.pdf", security: .reader)
            let many = try pdf(base, name: "页数超限.pdf", pages: Policy.maxPages + 1)
            let malformed = base.appending(path: "损坏.pdf")
            try LibraryFormat.pdfMagic.write(to: malformed)
            let blank = base.appending(path: "空白.txt")
            try Data(" \n\t".utf8).write(to: blank)
            let empty = base.appending(path: "空文件.pdf")
            try Data().write(to: empty)
            for url in [encrypted, many, malformed, blank, empty] {
                #expect(throws: Problem.self) { try LibraryStore.inspectImport(url) }
                #expect(throws: Problem.self) { try LibraryStore.importFiles([.init(url: scan), .init(url: url)], into: initial) }
            }
            #expect(try LibraryStore.load(at: initial.root).revision == initial.revision)
            let originals = initial.root.appending(path: Policy.originals)
            #expect(try manager.contentsOfDirectory(atPath: originals.path).isEmpty)
        }
    }

    @Test func alreadyReadableEncryptedTextRetainsLegacyAccessWithoutRenderingOrUnlocking() throws {
        try fixture { base, initial, _ in
            let text = try pdf(base, name: "仅所有者密码.pdf", textPage: 0, security: .owner)
            let pdf = try LibraryFormat.pdfDocument(Data(contentsOf: text))
            #expect(pdf.isEncrypted && !pdf.isLocked)
            #expect(throws: Problem.self) { try LibraryFormat.pdfPage(pdf, at: 0, forRendering: true) }
            let saved = try LibraryStore.importFiles([.init(url: text)], into: initial)
            #expect(try LibraryStore.usage(of: saved).schema == Policy.schema)
            let opened = try LibraryStore.load(at: saved.root)
            #expect(opened.documents.first?.sources.first?.segments.first?.text.contains("PageText") == true)
            let scan = try self.pdf(base, name: "加密扫描.pdf", security: .owner)
            #expect(throws: Problem.self) { try LibraryStore.inspectImport(scan) }
            let locked = try self.pdf(base, name: "需密码的文字.pdf", textPage: 0, security: .reader)
            #expect(throws: Problem.self) { try LibraryStore.inspectImport(locked) }
        }
    }

    @Test func pageBoundsRespectExistingTextAndRefuseUnsafeRasterSizes() throws {
        try fixture { base, _, _ in
            let wide = try pdf(base, name: "长图.pdf", textPage: 0, width: 20_000)
            let bytes = try Data(contentsOf: wide)
            let pdf = try LibraryFormat.pdfDocument(bytes)
            #expect(throws: Problem.self) { try LibraryFormat.pdfPage(pdf, at: -1) }
            #expect(throws: Problem.self) { try LibraryFormat.pdfPage(pdf, at: pdf.pageCount) }
            #expect(try LibraryFormat.segments(bytes, ext: "PDF").first?.text.contains("PageText") == true)
            #expect(throws: Problem.self) { try LibraryFormat.pdfPage(pdf, at: 0, forRendering: true) }
        }
    }
}
