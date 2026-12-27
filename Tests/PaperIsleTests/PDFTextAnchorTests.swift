import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("PDF 原页定位契约")
struct PDFTextAnchorTests {
    private let digest = LibraryFormat.sha(Data("测试文档".utf8))
    private let locator = "第 7 页"

    private func sample(_ rows: [Segment], name: String = "手册.PDF", digest value: String? = nil) -> (Entry, ReadingPage) {
        let file = Source(name: name, digest: value ?? digest, segments: rows)
        let doc = Document(title: "说明", body: "说明文字", sources: [file])
        let library = Library(id: UUID(), name: "临时库", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc])
        let entry = Entry(library: library, mode: .readOnly, doc: doc)
        return (entry, ReadingPage(entry: entry, sourceID: file.id))
    }

    @Test func onlyCanonicalPhysicalPageNumbersAreAccepted() {
        for number in PDFPageLabel.first...Policy.maxPages {
            #expect(PDFPageLabel.number(PDFPageLabel.format(number)) == number)
        }
        for bad in ["", " 第 7 页", "第 7 页\n", "第 07 页", "第 +7 页", "第 0 页", "第 ７ 页",
                    "第 7 行", "第 \(Policy.maxPages + 1) 页", "第 \(Int.max) 页", "第 7 页 / 9"] {
            #expect(PDFPageLabel.number(bad) == nil)
        }
    }

    @Test func skippedPagesAndDuplicateQuotesRetainTheSelectedOccurrence() throws {
        let quote = "原文"
        let (entry, page) = sample([.init(locator: "第 2 页", text: quote), .init(locator: locator, text: "原文🌲原文")])
        let span = (page.text as NSString).range(of: quote, options: .backwards)
        let map = try PDFReadingMap(entry: entry, page: page)
        let anchor = try map.capture(span, quote: quote, locator: locator)
        #expect(anchor.number == 7 && anchor.offset == "原文🌲".utf16.count && anchor.digest == digest)
        #expect(try map.locate(anchor, quote: quote, locator: locator) == span)
        #expect(throws: Problem.self) { try map.capture(span, quote: quote, locator: "第 2 页") }
        #expect(throws: Problem.self) { try map.locate(anchor, quote: quote, locator: "第 2 页") }
        let label = (page.text as NSString).range(of: locator)
        #expect(throws: Problem.self) { try map.capture(label, quote: locator, locator: locator) }
        for bad in [NSRange(location: NSNotFound, length: 1), NSRange(location: span.location, length: Int.max)] {
            #expect(throws: Problem.self) { try map.capture(bad, quote: quote, locator: locator) }
        }
    }

    @Test func malformedSourcesAndReorderedOrDuplicatePagesAreRejected() {
        let row = Segment(locator: locator, text: "资料")
        for (entry, page) in [sample([row, row]), sample([row, .init(locator: "第 3 页", text: "内容")]),
                              sample([row], name: "普通.txt"), sample([row], digest: "unknown"),
                              sample([.init(locator: "第 0 页", text: "伪造")]), sample([])] {
            #expect(throws: Problem.self) { try PDFReadingMap(entry: entry, page: page) }
        }
    }

    @Test func bytesBoundariesAndDigestAreCheckedBeforeReadingRanges() throws {
        let (entry, page) = sample([.init(locator: locator, text: "e\u{301}中文")])
        let map = try PDFReadingMap(entry: entry, page: page)
        let anchor = PDFTextAnchor(digest: digest, number: 7, offset: 0)
        #expect(throws: Problem.self) { try map.locate(anchor, quote: "e", locator: locator) }
        #expect(throws: Problem.self) { try map.locate(anchor, quote: "é", locator: locator) }
        #expect(try map.locate(anchor, quote: "e\u{301}", locator: locator).length == 2)
        for bad in [PDFTextAnchor(digest: LibraryFormat.sha(Data()), number: 7, offset: 0),
                    PDFTextAnchor(digest: digest, number: 7, offset: -1),
                    PDFTextAnchor(digest: digest, number: 7, offset: Int.max),
                    PDFTextAnchor(digest: digest, number: 7, offset: 3)] {
            #expect(throws: Problem.self) { try map.locate(bad, quote: "中文", locator: locator) }
        }
    }
}
