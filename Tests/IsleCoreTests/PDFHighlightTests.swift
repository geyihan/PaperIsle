import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing
@testable import IsleCore

@Suite("PDF 原页高亮渲染")
struct PDFHighlightTests {
    private static let word = "HELLO"
    private static let second = "WORLD"

    private func fixture(rotation: Int = 0, large: Bool = false) throws -> Data {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var bounds = CGRect(x: 0, y: 0, width: large ? 1600 : 330, height: 220)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        context.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
        for (row, string) in [Self.word, Self.second].enumerated() {
            let line = NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            context.textPosition = CGPoint(x: 57, y: 154 - row * 46)
            CTLineDraw(CTLineCreateWithAttributedString(line as CFAttributedString), context)
        }
        context.endPDFPage()
        context.closePDF()
        let document = try #require(PDFDocument(data: data as Data))
        let page = try #require(document.page(at: 0))
        page.setBounds(bounds.insetBy(dx: 16, dy: 12), for: .cropBox)
        page.rotation = rotation
        return try #require(document.dataRepresentation())
    }

    private func containsColor(_ image: CGImage, in region: CGRect) throws -> Bool {
        let sample = try #require(image.cropping(to: region.integral))
        let rgba = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let context = try #require(CGContext(data: nil, width: sample.width, height: sample.height,
                                             bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: rgba))
        context.draw(sample, in: CGRect(x: 0, y: 0, width: sample.width, height: sample.height))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        for row in 0..<sample.height {
            for column in 0..<sample.width {
                let index = row * context.bytesPerRow + column * 4
                if Int(pixels[index]) - Int(pixels[index + 2]) > 40 { return true }
            }
        }
        return false
    }

    @Test(arguments: [0, 90, 180, 270])
    func rotatedCropMarksOnlyChosenLine(_ rotation: Int) throws {
        let data = try fixture(rotation: rotation)
        let digest = LibraryFormat.sha(data)
        let source = Source(name: "核对.pdf", digest: digest, segments: try LibraryFormat.segments(data, ext: "pdf"))
        let text = try #require(source.segments.first?.text)
        let first = try PDFTextSelection(bytes: data, digest: digest, number: 1,
                                         offset: (text as NSString).range(of: Self.word).location, quote: Self.word)
        let second = try PDFTextSelection(bytes: data, digest: digest, number: 1,
                                          offset: (text as NSString).range(of: Self.second).location, quote: Self.second)
        let original = try OCRRecognizer.preview(data, for: source, page: 1)
        let marked = try first.highlightedPage()
        #expect(marked.width == original.width && marked.height == original.height)
        let document = try #require(PDFDocument(data: data))
        let ref = try #require(document.page(at: 0)?.pageRef)
        let raster = CGRect(x: 0, y: 0, width: marked.width, height: marked.height)
        let transform = ref.getDrawingTransform(.cropBox, rect: raster, rotate: 0, preserveAspectRatio: true)
        func pixels(_ line: CGRect) -> CGRect {
            let mapped = line.applying(transform)
            return CGRect(x: mapped.minX, y: raster.height - mapped.maxY, width: mapped.width, height: mapped.height)
        }
        let firstBox = pixels(try #require(first.lines.first))
        let otherBox = pixels(try #require(second.lines.first))
        #expect(try containsColor(marked, in: firstBox))
        #expect(try !containsColor(marked, in: otherBox))
        #expect(try !containsColor(original, in: firstBox))
        #expect(LibraryFormat.sha(data) == digest)
    }

    @Test func multilineSelectionAndPixelBudget() throws {
        let data = try fixture(large: true)
        let quote = try #require(LibraryFormat.segments(data, ext: "pdf").first?.text)
        let selected = try PDFTextSelection(bytes: data, digest: LibraryFormat.sha(data), number: 1, offset: 0, quote: quote)
        #expect(selected.lines.count == 2)
        let rendered = try selected.highlightedPage()
        #expect(rendered.width == OCRRecognizer.Limits.maxEdge)
    }

    @Test func cancelledRenderingCannotReturnAPreview() async throws {
        let data = try fixture()
        let task = Task {
            let selection = try PDFTextSelection(bytes: data, digest: LibraryFormat.sha(data), number: 1,
                                                  offset: 0, quote: Self.word)
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try selection.highlightedPage()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
