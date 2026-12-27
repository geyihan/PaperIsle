import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision
import OSLog

/// Synchronous by design. A caller owns the background job, cancellation, and
/// the decision to persist a complete record. Recognition never opens a path.
package enum OCRRecognizer {
    enum Limits {
        static let log = Logger(subsystem: Policy.subsystem, category: "local-ocr")
        static let maxEdge = 2_560
        static let minEdge = 16
        static let pixelsPerPoint: CGFloat = 3
        static let bitsPerComponent = 8
        static let highlight = CGColor(red: 1, green: 0.78, blue: 0.12, alpha: 0.48)
        static let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
        static let quarterTurn = 90
        static let halfTurn = quarterTurn * 2
        static let singleFrame = 1
        static let firstPage = 1
        static let requiredLanguages = ["zh-Hans", "en-US"]
        static let optionalLanguages = ["zh-Hant"]
        static let revision = VNRecognizeTextRequestRevision3
        static let candidates = 1
        static let newline = "\n"
        static let invalid = Problem("仅能识别有效的图片或 PDF，原件为空、损坏或大小超限。")
        static let invalidPage = Problem("页码无效或无法安全渲染该页。")
        static let encrypted = Problem("受加密保护的 PDF 不支持本机文字识别。")
        static let unsupported = Problem("本机暂不支持所需的文字识别语言。")
        static let failed = Problem("本机文字识别失败，未保存不完整的结果。")
    }

    package static func recognize(_ bytes: Data, for source: Source,
                                  progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws -> OCRRecord {
        let trace = UUID().uuidString
        Limits.log.info("Recognition started \(trace, privacy: .public)")
        do {
            let input = try Input(bytes, source: source)
            var pages = [OCRPage]()
            var budget = OCRRecord.TextBudget()
            var embedded = OCRRecord.TextBudget()
            progress(.zero, input.count)
            for index in 0..<input.count {
                try Task.checkCancellation()
                let number = index + Limits.firstPage
                try autoreleasepool {
                    if let native = try input.nativeText(at: index), !native.isEmpty {
                        try embedded.consume(native)
                        return
                    }
                    let text = try read(input.image(at: index))
                    guard !text.isEmpty else { return }
                    try budget.add(text)
                    pages.append(OCRPage(number: number, text: text))
                }
                try Task.checkCancellation()
                progress(number, input.count)
            }
            try Task.checkCancellation()
            let result = try OCRRecord(digest: source.digest, kind: input.kind, pageCount: input.count, pages: pages)
            Limits.log.info("Recognition completed \(trace, privacy: .public), pages with text \(pages.count)")
            return result
        } catch is CancellationError {
            Limits.log.info("Recognition cancelled \(trace, privacy: .public)")
            throw CancellationError()
        } catch {
            Limits.log.error("Recognition stopped \(trace, privacy: .public), code \((error as NSError).code)")
            throw error
        }
    }

    /// Reopen verified bytes for a particular result. Native text pages are
    /// renderable here even though they are never sent to Vision.
    package static func preview(_ bytes: Data, for source: Source, page: Int) throws -> CGImage {
        guard (Limits.firstPage...Policy.maxPages).contains(page) else { throw Limits.invalidPage }
        let input = try Input(bytes, source: source)
        guard page <= input.count else { throw Limits.invalidPage }
        let image = try input.image(at: page - Limits.firstPage)
        try Task.checkCancellation()
        return image
    }

    private enum Input {
        case pdf(PDFDocument)
        case image(CGImageSource, Int)

        init(_ bytes: Data, source: Source) throws {
            try Task.checkCancellation()
            guard !bytes.isEmpty, bytes.count <= Policy.maxBytes else { throw Limits.invalid }
            try LibraryFormat.validateOriginal(name: source.name, digest: source.digest)
            let ext = (source.name as NSString).pathExtension.lowercased()
            guard LibraryFormat.sha(bytes) == source.digest else { throw LibraryFormat.changed }
            switch AttachmentFormat.kind(ext: ext) {
            case .pdf:
                let document = try LibraryFormat.pdfDocument(bytes)
                guard !document.isEncrypted else { throw Limits.encrypted }
                self = .pdf(document)
            case .image:
                // Reuse import checks for type, encoded size, frames and total pixels.
                _ = try AttachmentFormat.segments(bytes, ext: ext)
                let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
                guard let image = CGImageSourceCreateWithData(bytes as CFData, options as CFDictionary) else {
                    throw Limits.invalid
                }
                let count = AttachmentFormat.imageTypes[ext] == .tiff ? CGImageSourceGetCount(image) : Limits.singleFrame
                guard (Limits.firstPage...Policy.maxPages).contains(count) else { throw Limits.invalid }
                self = .image(image, count)
            default: throw Limits.invalid
            }
            try Task.checkCancellation()
        }

        var count: Int {
            switch self {
            case .pdf(let pdf): return pdf.pageCount
            case .image(_, let count): return count
            }
        }

        var kind: AttachmentFormat.Kind {
            switch self {
            case .pdf: return .pdf
            case .image: return .image
            }
        }

        func nativeText(at index: Int) throws -> String? {
            guard case .pdf(let pdf) = self else { return nil }
            return try LibraryFormat.pdfPage(pdf, at: index).string?.clean
        }

        func image(at index: Int) throws -> CGImage {
            try Task.checkCancellation()
            switch self {
            case .image(let source, _):
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: Limits.maxEdge
                ]
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
                      CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else { throw Limits.invalidPage }
                // Transparent black letters would disappear if the alpha channel
                // were discarded. Composite over the same white as a paper page.
                return try bitmap(width: image.width, height: image.height) { context, bounds in
                    context.draw(image, in: bounds)
                }
            case .pdf(let pdf):
                let checked = try LibraryFormat.pdfPage(pdf, at: index, forRendering: true)
                guard let page = checked.pageRef else { throw Limits.invalidPage }
                return try rasterize(page)
            }
        }
    }

    /// Both the original and its optional native-text highlights use the
    /// same PDF-to-device transform, including crop origin and page rotation.
    static func rasterize(_ page: CGPDFPage, highlights: [CGRect] = []) throws -> CGImage {
        try Task.checkCancellation()
        let crop = page.getBoxRect(.cropBox)
        guard crop.origin.x.isFinite, crop.origin.y.isFinite, crop.width.isFinite, crop.height.isFinite,
              crop.width > .zero, crop.height > .zero,
              highlights.count <= Policy.maxClippingCharacters,
              highlights.allSatisfy({ !$0.isNull && !$0.isEmpty && crop.contains($0) }),
              page.rotationAngle.isMultiple(of: Int32(Limits.quarterTurn)) else { throw Limits.invalidPage }
        let swapped = !page.rotationAngle.isMultiple(of: Int32(Limits.halfTurn))
        let scale = min(CGFloat(Limits.maxEdge) / max(crop.width, crop.height), Limits.pixelsPerPoint)
        let width = min(CGFloat(Limits.maxEdge), ceil((swapped ? crop.height : crop.width) * scale))
        let height = min(CGFloat(Limits.maxEdge), ceil((swapped ? crop.width : crop.height) * scale))
        guard width.isFinite, height.isFinite else { throw Limits.invalidPage }
        let image = try bitmap(width: Int(width), height: Int(height)) { context, bounds in
            context.concatenate(page.getDrawingTransform(.cropBox, rect: bounds, rotate: .zero, preserveAspectRatio: true))
            context.saveGState()
            context.drawPDFPage(page)
            context.restoreGState()
            guard !highlights.isEmpty, !Task.isCancelled else { return }
            context.setBlendMode(.multiply)
            context.setFillColor(Limits.highlight)
            context.fill(highlights)
        }
        try Task.checkCancellation()
        return image
    }

    private static func bitmap(width: Int, height: Int, draw: (CGContext, CGRect) -> Void) throws -> CGImage {
        try Task.checkCancellation()
        let sizes = 1...Limits.maxEdge
        guard sizes.contains(width), sizes.contains(height),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: Limits.bitsPerComponent, bytesPerRow: .zero,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: Limits.bitmapInfo)
        else { throw Limits.invalidPage }
        let bounds = CGRect(x: .zero, y: .zero, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        draw(context, bounds)
        guard let result = context.makeImage() else { throw Limits.invalidPage }
        return result
    }

    private static func read(_ image: CGImage) throws -> String {
        try Task.checkCancellation()
        guard min(image.width, image.height) >= Limits.minEdge else { return "" }
        let request = VNRecognizeTextRequest()
        request.revision = Limits.revision
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        do {
            let supported = try request.supportedRecognitionLanguages()
            guard Limits.requiredLanguages.allSatisfy(supported.contains) else { throw Limits.unsupported }
            request.recognitionLanguages = Limits.requiredLanguages + Limits.optionalLanguages.filter(supported.contains)
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch let problem as Problem {
            throw problem
        } catch {
            try Task.checkCancellation()
            Limits.log.error("Vision failed with code \((error as NSError).code)")
            throw Limits.failed
        }
        try Task.checkCancellation()
        guard let observations = request.results else { throw Limits.failed }
        var remaining = Policy.maxRecord
        var lines = [String]()
        for observation in observations {
            try Task.checkCancellation()
            guard let result = observation.topCandidates(Limits.candidates).first else { continue }
            let text = result.string.clean
            guard !text.isEmpty else { continue }
            let size = text.utf8.count + (lines.isEmpty ? .zero : Limits.newline.utf8.count)
            guard size <= remaining else { throw OCRRecord.tooLarge }
            lines.append(text)
            remaining -= size
        }
        return lines.joined(separator: Limits.newline)
    }
}
