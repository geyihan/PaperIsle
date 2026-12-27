import CoreGraphics
import CoreText
import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

enum PDFOriginalFixture {
    static let phrase = "REPORT"
    static let repeated = "REPORT AND REPORT"
    static let physicalPage = 3

    static func bytes() throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 440, height: 260)
        let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        for text in [phrase, "", repeated] {
            pdf.beginPDFPage(nil)
            if !text.isEmpty {
                let line = NSAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font
                ])
                pdf.textPosition = CGPoint(x: 40, y: 140)
                CTLineDraw(CTLineCreateWithAttributedString(line as CFAttributedString), pdf)
            }
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return data as Data
    }

    static func request(at home: URL) throws -> PDFOriginalRequest {
        let original = home.appending(path: "样本.pdf")
        try bytes().write(to: original)
        let base = try LibraryStore.create(at: home.appending(path: "临时库"), name: "核对")
        let library = try LibraryStore.importFiles([ImportFile(url: original)], into: base)
        let doc = try #require(library.documents.first)
        let file = try #require(doc.sources.first)
        let entry = Entry(library: library, mode: .readOnly, doc: doc)
        let page = ReadingPage(entry: entry, sourceID: file.id)
        let span = (page.text as NSString).range(of: phrase, options: .backwards)
        let item = try ClippingAnchor.capture(entry: entry, page: page, selection: span)
        return PDFOriginalRequest(entry: entry, item: item)
    }
}

@Suite("PDF 原件读取与页内选区")
struct PDFOriginalTests {
    @Test func selectSecondOccurrenceAfterBlankPage() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let request = try PDFOriginalFixture.request(at: home)
        let anchor = try #require(request.item.pdfAnchor)
        #expect(anchor.number == PDFOriginalFixture.physicalPage)
        let selected = try request.selection()
        let range = (PDFOriginalFixture.repeated as NSString).range(of: PDFOriginalFixture.phrase, options: .backwards)
        #expect(selected.range == range)
        #expect(selected.lines.count == 1 && selected.lines.allSatisfy { !$0.isEmpty && !$0.isNull })
        let file = try #require(request.entry.doc.sources.first)
        let first = try LibraryStore.pdfSelection(file, document: request.entry.doc.id, in: request.entry.library,
                                         number: anchor.number, offset: 0, quote: request.item.quote)
        let a = try #require(first.lines.first)
        let b = try #require(selected.lines.first)
        #expect(a.maxX < b.minX)
    }

    @Test func damagedOrReplacedOriginalCannotOpen() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let request = try PDFOriginalFixture.request(at: home)
        let source = try #require(request.entry.doc.sources.first)
        #expect(throws: Problem.self) {
            try LibraryStore.pdfSelection(source, document: UUID(), in: request.entry.library,
                                          number: 1, offset: 0, quote: PDFOriginalFixture.phrase)
        }
        let target = try ClippingDestination.verified(request.item, entry: request.entry)
        #expect(target.sourceID == source.id)
        let file = try LibraryStore.sourceURL(source, in: request.entry.library)
        try Data("invalid".utf8).write(to: file, options: .atomic)
        #expect(throws: Problem.self) { try request.selection() }
        #expect(throws: Problem.self) { try ClippingDestination.verified(request.item, entry: request.entry) }
    }

    @Test func impossiblePageOrOffsetAndWrongTextAreRejected() throws {
        let data = try PDFOriginalFixture.bytes()
        let digest = LibraryFormat.sha(data)
        for (number, offset, quote) in [(0, 0, "REPORT"), (2, 0, "REPORT"), (4, 0, "REPORT"),
                                        (3, Int.max, "REPORT"), (3, -1, "REPORT"), (3, 0, "Report")] {
            #expect(throws: Problem.self) {
                try PDFTextSelection(bytes: data, digest: digest, number: number, offset: offset, quote: quote)
            }
        }
        #expect(throws: Problem.self) {
            try PDFTextSelection(bytes: data, digest: LibraryFormat.sha(Data()), number: 1, offset: 0, quote: "REPORT")
        }
    }
}
