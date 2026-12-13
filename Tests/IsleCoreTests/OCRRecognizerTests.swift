import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Testing
@testable import IsleCore

@Suite(.serialized)
struct OCRRecognizerTests {
    private enum Sample {
        static let width = 1_200
        static let height = 400
        static let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        static let chinese = "知识管理"
        static let english = "PROJECT ORBIT"
        static let embedded = "NATIVE TEXT"
        static let fontSize: CGFloat = 96
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var results = [[Int]]()
        func update(_ done: Int, _ count: Int) { lock.withLock { results.append([done, count]) } }
        var steps: [[Int]] { lock.withLock { results } }
    }

    private func draw(_ string: String, at y: CGFloat, in context: CGContext) {
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, Sample.fontSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]
        let line = NSAttributedString(string: string, attributes: attributes)
        context.textPosition = CGPoint(x: 72, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(line as CFAttributedString), context)
    }

    private func image(blank: Bool = false, width: Int = Sample.width) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: Sample.height,
                                             bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if !blank {
            draw(Sample.english, at: 237, in: context)
            draw(Sample.chinese, at: 70, in: context)
        }
        return try #require(context.makeImage())
    }

    private func encode(_ images: [CGImage], type: UTType = .png) throws -> Data {
        let data = NSMutableData()
        let output = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, images.count, nil))
        for image in images { CGImageDestinationAddImage(output, image, nil) }
        try #require(CGImageDestinationFinalize(output))
        return data as Data
    }

    private func pdf(mixed: Bool = true) throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = Sample.bounds
        let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        if mixed {
            pdf.beginPDFPage(nil)
            draw(Sample.embedded, at: 155, in: pdf)
            pdf.endPDFPage()
            pdf.beginPDFPage(nil)
            pdf.endPDFPage()
        }
        pdf.beginPDFPage(nil)
        pdf.draw(try image(), in: box)
        pdf.endPDFPage()
        pdf.closePDF()
        return data as Data
    }

    private func source(_ bytes: Data, name: String) -> Source {
        Source(name: name, digest: LibraryFormat.sha(bytes), segments: [])
    }

    @Test func recognizesRealTransparentBilingualImageUsingVision() throws {
        let bytes = try encode([image()])
        let input = source(bytes, name: "资料.PNG")
        let steps = Progress()
        let record = try OCRRecognizer.recognize(bytes, for: input) { steps.update($0, $1) }
        #expect(record.kind == .image)
        #expect(record.digest == input.digest)
        #expect(steps.steps == [[0, 1], [1, 1]])
        #expect(record.pages.map(\.number) == [1])
        let text = try #require(record.pages.first?.text)
        #expect(text.localizedCaseInsensitiveContains("ORBIT"))
        #expect(text.filter { !$0.isWhitespace }.contains(Sample.chinese))
    }

    @Test func mixedPDFSkipsNativeTextAndBlankPageAndRetainsOriginalPageNumber() throws {
        let bytes = try pdf()
        let input = source(bytes, name: "混合.pdf")
        let steps = Progress()
        let record = try OCRRecognizer.recognize(bytes, for: input) { steps.update($0, $1) }
        #expect(record.kind == .pdf)
        #expect(steps.steps == [[0, 3], [1, 3], [2, 3], [3, 3]])
        #expect(record.pageCount == 3)
        #expect(record.pages.map(\.number) == [3])
        let text = try #require(record.pages.first?.text)
        #expect(text.localizedCaseInsensitiveContains("ORBIT"))
        for page in [1, 3] {
            let preview = try OCRRecognizer.preview(bytes, for: input, page: page)
            #expect(preview.width <= OCRRecognizer.Limits.maxEdge)
            #expect(preview.width > preview.height)
        }
    }

    @Test func entirelyScannedPDFProducesSearchablePage() throws {
        let bytes = try pdf(mixed: false)
        let segments = try LibraryFormat.segments(bytes, ext: Policy.pdfExtension)
        #expect(segments.isEmpty)
        let record = try OCRRecognizer.recognize(bytes, for: source(bytes, name: "整页扫描.pdf"))
        #expect(record.pages.map(\.number) == [1])
        #expect(record.pages.first?.text.localizedCaseInsensitiveContains("ORBIT") == true)
    }

    @Test func previewHonorsPDFRotationAndRejectsOversizeBoxes() throws {
        let document = try #require(PDFDocument(data: try pdf(mixed: false)))
        let page = try #require(document.page(at: 0))
        page.rotation = OCRRecognizer.Limits.quarterTurn
        let rotated = try #require(document.dataRepresentation())
        let output = try OCRRecognizer.preview(rotated, for: source(rotated, name: "旋转.pdf"), page: 1)
        #expect(output.height > output.width)
        #expect(max(output.height, output.width) <= OCRRecognizer.Limits.maxEdge)

        let huge = CGRect(x: 0, y: 0, width: 25_000, height: Sample.height)
        page.setBounds(huge, for: .mediaBox)
        page.setBounds(huge, for: .cropBox)
        let enlarged = try #require(document.dataRepresentation())
        #expect(throws: Problem.self) {
            try OCRRecognizer.preview(enlarged, for: source(enlarged, name: "大页面.pdf"), page: 1)
        }
    }

    @Test func multipleTIFFPagesKeepPhysicalPositionsAndBlankResultsAreCacheable() throws {
        let blank = try image(blank: true)
        let pages = try encode([blank, image()], type: .tiff)
        let input = source(pages, name: "装订.tif")
        let record = try OCRRecognizer.recognize(pages, for: input)
        #expect(record.kind == .image)
        #expect(record.pageCount == 2)
        #expect(record.pages.map(\.number) == [2])
        let second = try OCRRecognizer.preview(pages, for: input, page: 2)
        #expect(second.width == Sample.width)
        let empty = try encode([blank])
        let emptyRecord = try OCRRecognizer.recognize(empty, for: source(empty, name: "留白.png"))
        #expect(emptyRecord.pages.isEmpty)
        #expect(emptyRecord.pageCount == 1)
    }

    @Test func downsampledImageIsBoundedAndPreviewDoesNotTrustPageNumbers() throws {
        let bytes = try encode([image(width: OCRRecognizer.Limits.maxEdge * 2)])
        let input = source(bytes, name: "宽图.png")
        let sample = try OCRRecognizer.preview(bytes, for: input, page: 1)
        #expect(sample.width == OCRRecognizer.Limits.maxEdge)
        #expect(abs(sample.height - Sample.height / 2) <= 1)
        for page in [Int.min, -1, 0, 2, Policy.maxPages + 1, Int.max] {
            #expect(throws: Problem.self) { try OCRRecognizer.preview(bytes, for: input, page: page) }
        }
    }

    @Test func originalSizeDigestAndTypeAreVerifiedBeforeProgressOrPreview() throws {
        let bytes = try encode([image()])
        let other = try encode([image(blank: true)])
        let invalid = Data("not a PDF".utf8)
        let tooBig = Data(repeating: 0, count: Policy.maxBytes + 1)
        let cases = [
            (bytes, source(other, name: "替换.png")),
            (bytes, source(bytes, name: "伪装.pdf")),
            (bytes, source(bytes, name: "伪装.jpg")),
            (bytes, source(bytes, name: "不识别.txt")),
            (bytes, source(bytes, name: "../跨目录.png")),
            (invalid, source(invalid, name: "无效.pdf")),
            (Data(), source(Data(), name: "空.png")),
            (tooBig, source(tooBig, name: "超限.png"))
        ]
        let steps = Progress()
        for (data, item) in cases {
            #expect(throws: Problem.self) {
                try OCRRecognizer.recognize(data, for: item) { steps.update($0, $1) }
            }
            #expect(throws: Problem.self) { try OCRRecognizer.preview(data, for: item, page: 1) }
        }
        #expect(steps.steps.isEmpty)
    }

    @Test func cancellationAtPageBoundaryDoesNotReturnAPartialResult() async throws {
        let bytes = try pdf()
        let input = source(bytes, name: "中途取消.pdf")
        let steps = Progress()
        let job = Task.detached {
            try OCRRecognizer.recognize(bytes, for: input) { done, total in
                steps.update(done, total)
                if done == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(steps.steps == [[0, 3], [1, 3]])
    }
}
