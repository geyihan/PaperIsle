import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
import zlib
@testable import IsleCore
@testable import IsleStorage

struct AttachmentTests {
    private let fm = FileManager.default
    private let document = """
    <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
      <w:body><w:p><w:r><w:t>部门</w:t></w:r><w:r><w:t>手册</w:t></w:r></w:p>
        <w:p><w:del><w:r><w:t>已删除</w:t></w:r></w:del><w:r><w:t>验收标准</w:t></w:r></w:p></w:body>
    </w:document>
    """

    private func fixture(_ body: (URL) throws -> Void) throws {
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try body(root)
    }

    /// Build a tiny independent OOXML ZIP fixture in memory, including raw DEFLATE.
    private func archive(_ main: String, type: String, body: String,
                         extra: [(String, String)] = [], deflate: Bool = true) throws -> Data {
        let types = """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Override PartName="/\(main)" ContentType="application/vnd.openxmlformats-officedocument.\(type).main+xml"/>
        </Types>
        """
        func short(_ value: Int) -> Data {
            var little = UInt16(value).littleEndian
            return withUnsafeBytes(of: &little) { Data($0) }
        }
        func long(_ value: Int) -> Data {
            var little = UInt32(value).littleEndian
            return withUnsafeBytes(of: &little) { Data($0) }
        }
        let parts = [("[Content_Types].xml", types), (main, body)] + extra
        var payload = Data(), central = Data()
        for (path, content) in parts {
            let bytes = Data(content.utf8), name = Data(path.utf8), offset = payload.count
            let checksum = bytes.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
            let packed = deflate ? try (bytes as NSData).compressed(using: .zlib) as Data : bytes
            var fields = short(20) + short(0) + short(deflate ? 8 : 0) + long(0)
            fields.append(long(Int(checksum)) + long(packed.count) + long(bytes.count))
            fields.append(short(name.count) + short(0))
            payload.append(long(0x04034b50) + fields + name + packed)
            central.append(long(0x02014b50) + short(20) + fields)
            central.append(long(0) + short(0) + long(0) + long(offset) + name)
        }
        var end = long(0x06054b50) + long(0) + short(parts.count) + short(parts.count)
        end.append(long(central.count) + long(payload.count) + short(0))
        return payload + central + end
    }

    private func word(_ text: String, extra: [(String, String)] = [], deflate: Bool = true) throws -> Data {
        try archive("word/document.xml", type: "wordprocessingml.document", body: text, extra: extra, deflate: deflate)
    }

    private func image(_ type: UTType) throws -> Data {
        let bytes = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil))
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                             bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(dest, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(dest))
        return bytes as Data
    }

    @Test func extractsWordParagraphsAndRejectsTypeConfusionAndDamage() throws {
        for compressed in [true, false] {
            let bytes = try word(document, deflate: compressed)
            let actual = try LibraryFormat.segments(bytes, ext: "docx")
            #expect(actual.map(\.text) == ["部门手册", "验收标准"])
            #expect(actual.map(\.locator) == ["第 1 段", "第 2 段"])
            #expect(throws: Problem.self) { try LibraryFormat.segments(bytes, ext: "pptx") }
            #expect(throws: Problem.self) { try LibraryFormat.segments(Data(bytes.dropLast()), ext: "docx") }
            var corrupt = bytes
            corrupt[55] ^= 1
            #expect(throws: Problem.self) { try LibraryFormat.segments(corrupt, ext: "docx") }
        }
        for name in ["../secret.xml", "word/vbaProject.bin", "word/activeX/activeX1.bin", "Word/Document.XML"] {
            let file = try word(document, extra: [(name, "invalid")])
            #expect(throws: Problem.self) { try LibraryFormat.segments(file, ext: "docx") }
        }
        for bad in ["<!DOCTYPE document>" + document, String(document.dropLast(10)), "<document/>"] {
            let file = try word(bad)
            #expect(throws: Problem.self) { try LibraryFormat.segments(file, ext: "docx") }
        }
    }

    @Test func extractsSheetRowsAndSharedStringsWithoutRunningFormulas() throws {
        let schema = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        func sheet(_ index: Int) throws -> Data {
            let shared = "<sst xmlns=\"\(schema)\"><si><t>交付</t></si></sst>"
            let values = """
            <worksheet xmlns="\(schema)"><sheetData><row r="8">
              <c t="s"><v>\(index)</v></c><c t="inlineStr"><is><t>日期</t></is></c>
              <c><f>1+1</f><v>2</v></c>
            </row></sheetData></worksheet>
            """
            return try archive("xl/workbook.xml", type: "spreadsheetml.sheet", body: "<workbook xmlns=\"\(schema)\"/>",
                               extra: [("xl/sharedStrings.xml", shared), ("xl/worksheets/sheet2.xml", values)])
        }
        let rows = try LibraryFormat.segments(sheet(0), ext: "xlsx")
        #expect(rows == [.init(locator: "工作表 2 · 第 8 行", text: "交付 · 日期 · 2")])
        #expect(throws: Problem.self) { try LibraryFormat.segments(sheet(1), ext: "xlsx") }
    }

    @Test func slidesAreReadInNumericPartOrder() throws {
        let schema = "http://schemas.openxmlformats.org/presentationml/2006/main"
        func slide(_ text: String) -> String {
            "<sld xmlns=\"\(schema)\"><p><t>\(text)</t></p></sld>"
        }
        let file = try archive("ppt/presentation.xml", type: "presentationml.presentation",
                               body: "<presentation xmlns=\"\(schema)\"/>",
                               extra: [("ppt/slides/slide10.xml", slide("第十")), ("ppt/slides/slide2.xml", slide("第二"))])
        let rows = try LibraryFormat.segments(file, ext: "pptx")
        #expect(rows.map(\.text) == ["第二", "第十"])
        #expect(rows.first?.locator == "幻灯片 2 · 第 1 段")
    }

    @Test func imagesNeedValidContentAndDoNotInventText() throws {
        for (ext, type) in [("png", UTType.png), ("JPG", .jpeg), ("tif", .tiff), ("gif", .gif)] {
            let bytes = try image(type)
            #expect(try LibraryFormat.segments(bytes, ext: ext).isEmpty)
            #expect(throws: Problem.self) { try LibraryFormat.segments(Data("伪装图片".utf8), ext: ext) }
            #expect(throws: Problem.self) { try LibraryFormat.segments(bytes, ext: "docx") }
        }
        let png = try image(.png)
        #expect(throws: Problem.self) { try LibraryFormat.segments(png, ext: "jpeg") }
        #expect(throws: Problem.self) { try LibraryFormat.segments(png.prefix(12), ext: "png") }
        #expect(AttachmentFormat.byteLimit(ext: "png") == Policy.maxBytes)
        #expect(AttachmentFormat.byteLimit(ext: "txt") == Policy.maxRecord)
    }

    @Test func roundTripImageAndWordExportDetachAndReferenceCounting() throws {
        try fixture { folder in
            let imageURL = folder.appending(path: "研发截图.PNG")
            let report = folder.appending(path: "交接.docx")
            try image(.png).write(to: imageURL)
            try word(document).write(to: report)
            let base = try LibraryStore.create(at: folder.appending(path: "资料"), name: "资料")
            let doc = Document(title: "说明", body: "")
            var library = try LibraryStore.save(doc, in: base, importing: [report, imageURL])
            let loaded = try LibraryStore.load(at: library.root)
            #expect(loaded.documents == library.documents)
            let first = try #require(loaded.documents.first)
            #expect(first.matches("验收标准") && first.matches("研发截图"))
            let picture = try #require(first.sources.last)
            let file = try LibraryStore.sourceURL(picture, in: loaded)
            let preview = try LibraryStore.attachmentPreviewBytes(at: file, for: picture)
            #expect(preview == (try Data(contentsOf: imageURL)))
            let copy = try LibraryStore.export(library, to: folder.appending(path: "副本"))
            #expect(try LibraryStore.load(at: copy.root).documents == loaded.documents)
            #expect(throws: Problem.self) { try LibraryStore.exportLegacy(library, to: folder.appending(path: "旧版")) }
            #expect(throws: Problem.self) { try LibraryStore.save(first, in: library, removing: Set(first.sources.map(\.id))) }
            #expect(throws: Problem.self) { try LibraryStore.save(first, in: library, removing: [UUID()]) }
            let second = Document(title: "另一个引用", body: "保留正文")
            library = try LibraryStore.save(second, in: library, importing: [imageURL])
            library = try LibraryStore.save(first, in: library, removing: [picture.id])
            #expect(fm.fileExists(atPath: file.path))
            let sharedDoc = try #require(library.documents.first { $0.id == second.id })
            library = try LibraryStore.save(sharedDoc, in: library, removing: Set(sharedDoc.sources.map(\.id)))
            #expect(!fm.fileExists(atPath: file.path))
            #expect(fm.fileExists(atPath: imageURL.path))
            #expect(try LibraryStore.load(at: library.root).documents == library.documents)
        }
    }
}
