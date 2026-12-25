import Foundation
import IsleCore
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import PaperIsle

@Suite("写作 · 自包含输出、分页与安全写入")
struct WritingOutputTests {
    private enum Sample {
        static let name = "输出测试"
        static let image = NoteImage.prefix + String(repeating: "b", count: 64) + ".png"
        static let figure = "![图片](\(image) \"width=320\")"
        static let code = "\u{60}\u{60}\u{60}"
        static let header = "| 项目 | 状态 |\n| --- | ---: |\n"
    }

    @Test func unsafeTextStaysInertAndCodeStaysLiteral() throws {
        let body = """
        # 章节
        **正文** <script>alert(1)</script>
        ![本地](file:///tmp/private.png)
        ![远程](https://example.invalid/abc.png)

        \(Sample.code)go
        **字面量**
        \(Sample.figure)
        \(Sample.code)
        """
        let output = try WritingOutput(title: "</title><script>", body: body, images: [:])
        let html = String(decoding: try output.html(), as: UTF8.self)
        #expect(html.contains("default-src 'none'"))
        #expect(!html.contains("<script>"))
        #expect(html.contains("&lt;script&gt;"))
        #expect(!html.contains("<img"))
        #expect(!html.contains("href="))
        #expect(html.contains("<strong>正文</strong>"))
        #expect(html.contains("**字面量**"))
        #expect(html.contains(Sample.image))
        #expect(try WritingOutput(title: "", body: body, images: [:]).title == TabPolicy.untitled)
    }

    @Test func controlledPictureOnlyAndRequestedWidth() throws {
        let bitmap = try #require(CGContext(data: nil, width: 18, height: 900, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(bitmap.makeImage())
        let body = "上文\n\(Sample.figure)\n下文"
        #expect(throws: Problem.self) { try WritingOutput(title: Sample.name, body: body, images: [:]) }
        let output = try WritingOutput(title: Sample.name, body: body, images: [Sample.image: image])
        let page = String(decoding: try output.html(), as: UTF8.self)
        #expect(page.contains("data:image/png;base64,"))
        #expect(page.contains("width=\"320\""))
        #expect(!page.contains(Sample.image))
        let pdf = try #require(PDFDocument(data: WritingPDF.render(output)))
        #expect(pdf.pageCount >= 2)
        #expect(pdf.string?.contains("下文") == true)
    }

    @Test func longCodeAndTablesBreakWithoutDroppingContent() throws {
        let rows = (1...100).map { "| 行\($0) | item\($0) |" }.joined(separator: "\n")
        let code = String(repeating: "X", count: 9_000)
        let body = Sample.header + rows + "\n\n" + Sample.code + "sh\n" + code + "\n" + Sample.code + "\n\nEND"
        let output = try WritingOutput(title: Sample.name, body: body, images: [:])
        let page = String(decoding: try output.html(), as: UTF8.self)
        #expect(page.components(separatedBy: "<tr>").count == 102)
        #expect(page.contains(code))
        let pdf = try #require(PDFDocument(data: WritingPDF.render(output)))
        #expect(pdf.pageCount > 3)
        let text = try #require(pdf.string)
        #expect(text.contains("END"))
        #expect(text.contains("item100"))
        #expect(text.filter { $0 == "X" }.count == code.count)
    }

    @Test func extraTallRowContinuesOnNextPage() throws {
        let columns = MarkdownTablePolicy.maxColumns
        let count = MarkdownTablePolicy.maxCell
        let cell = String(repeating: "汉", count: count)
        let body = ["表头", "---", cell].map {
            "| " + Array(repeating: $0, count: columns).joined(separator: " | ") + " |"
        }.joined(separator: "\n")
        let pdf = try #require(PDFDocument(data: WritingOutput.render(.print, title: Sample.name, body: body, images: [:])))
        #expect(pdf.pageCount > 1)
        #expect(pdf.string?.filter { $0 == "汉" }.count == count * columns)
    }

    @Test func invalidAndOversizeTextRejected() {
        for body in [" \n", "\u{0}", String(repeating: "X", count: Policy.maxNote + 1)] {
            #expect(throws: Problem.self) { try WritingOutput(title: Sample.name, body: body, images: [:]) }
        }
    }

    @Test func inlineOutputUsesLiveSyntaxAndEscapesOnce() throws {
        let text = "😀 **重点** ==高亮== ~~旧文~~ $x^2$"
        #expect(HTMLText.escaped("&<>\"'") == "&amp;&lt;&gt;&quot;&#39;")
        #expect(HTMLText.inline(text) == "😀 <strong>重点</strong> <mark>高亮</mark> <del>旧文</del> <var>x²</var>")
        let pdf = try #require(PDFDocument(data: WritingOutput.render(.pdf, title: Sample.name, body: text, images: [:])))
        #expect(pdf.string?.contains("旧文") == true)
        #expect(pdf.string?.contains("==") == false)
    }

    @Test func writeRejectsWrongTypeProtectedDirectoryAndOverwrite() throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let file = parent.appending(path: "review.html")
        let payload = try WritingOutput.render(.html, title: Sample.name, body: "示例", images: [:])
        #expect(throws: Problem.self) { try MarkdownExport.write(payload, as: .html, to: file, excluding: [parent]) }
        #expect(throws: Problem.self) { try MarkdownExport.write(payload, as: .pdf, to: file, excluding: []) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try MarkdownExport.write(payload, as: .html, to: file, excluding: [])
        #expect(throws: Problem.self) { try MarkdownExport.write(Data([1]), as: .html, to: file, excluding: []) }
        #expect(try Data(contentsOf: file) == payload)
    }
}
