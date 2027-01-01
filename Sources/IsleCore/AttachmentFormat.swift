import Foundation
import ImageIO
import UniformTypeIdentifiers
import OSLog

/// One allowlist for the picker, file scanner, importer, format validation and reader.
package enum AttachmentFormat {
    package enum Origin: String, Sendable {
        case newImport, verifiedOriginal, legacyReindex, compactReindex
    }

    package enum Kind: String, Sendable {
        case text = "文本", pdf = "PDF", image = "图片", word = "Word", workbook = "Excel", slides = "PowerPoint"
    }
    static let imageTypes: [String: UTType] = [
        "jpg": .jpeg, "jpeg": .jpeg, "png": .png, "heic": .heic, "gif": .gif,
        "tif": .tiff, "tiff": .tiff, "webp": .webP
    ]
    static let extensions = imageTypes.keys.sorted() + OfficeFormat.allCases.map(\.rawValue)
    package static let supported = "支持 Markdown、TXT、PDF（含扫描件）、图片和 Office 文档（DOCX、XLSX、PPTX）。"
    package static let notice = "图片和 Office 文档需纸屿 0.6 或更高版本。"
    private static let scanNotice = "整份无可读文字的 PDF 需纸屿 0.9.3 或更高版本。"

    package static func compatibilityNotice(for files: [URL]) -> String? {
        var notes = [String]()
        if files.contains(where: { kind(ext: $0.pathExtension) == .pdf }) { notes.append(scanNotice) }
        if files.contains(where: { requiresNewReader(ext: $0.pathExtension) }) { notes.append(notice) }
        return notes.isEmpty ? nil : notes.joined()
    }

    package static func kind(ext: String) -> Kind {
        let suffix = ext.lowercased()
        if imageTypes[suffix] != nil { return .image }
        if suffix == Policy.pdfExtension { return .pdf }
        switch OfficeFormat(rawValue: suffix) {
        case .word: return .word
        case .workbook: return .workbook
        case .slides: return .slides
        case nil: return .text
        }
    }

    package static func requiresNewReader(ext: String) -> Bool {
        extensions.contains(ext.lowercased())
    }

    package static func byteLimit(ext: String) -> Int {
        kind(ext: ext) == .text ? Policy.maxRecord : Policy.maxBytes
    }

    /// nil continues into the existing TXT, Markdown and PDF parser.
    /// An empty array is a valid original without extractable text.
    package static func segments(_ bytes: Data, ext: String, origin: Origin = .newImport) throws -> [Segment]? {
        let suffix = ext.lowercased()
        guard Policy.extensions.contains(suffix), !bytes.isEmpty, bytes.count <= byteLimit(ext: suffix) else {
            throw Problem("资料格式不支持、文件为空或超出单份容量上限。")
        }
        guard requiresNewReader(ext: suffix) else { return nil }
        try Task.checkCancellation()
        do {
            if let type = imageTypes[suffix] {
                _ = try verifyImage(bytes, type: type)
                return []
            }
            guard let office = OfficeFormat(rawValue: suffix) else { throw LibraryFormat.invalid }
            return try office.extract(bytes, origin: origin)
        } catch {
            if !(error is CancellationError) {
                Policy.logger.warning("Attachment rejected, type \(suffix, privacy: .public), size \(bytes.count)")
            }
            throw error
        }
    }

    private enum ImagePolicy {
        static let maxFrames = 300
        static let maxPixels = 64_000_000
        static let maxDimension = 32_768
        static let previewDimension = 128
        static let invalid = Problem("图片损坏、扩展名与内容不符或像素数量超过上限。")
    }

    /// Preview renderers must use the same file type, frame and pixel limits as import.
    package static func verifiedImage(_ data: Data, name: String) throws -> CGImageSource {
        try Task.checkCancellation()
        try LibraryFormat.validateName(name, file: true)
        guard !data.isEmpty, data.count <= Policy.maxBytes,
              let type = imageTypes[(name as NSString).pathExtension.lowercased()] else { throw ImagePolicy.invalid }
        return try verifyImage(data, type: type)
    }

    private static func verifyImage(_ data: Data, type: UTType) throws -> CGImageSource {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let detected = CGImageSourceGetType(source), detected as String == type.identifier,
              CGImageSourceGetStatus(source) == .statusComplete else { throw ImagePolicy.invalid }
        let count = CGImageSourceGetCount(source)
        guard (1...ImagePolicy.maxFrames).contains(count) else { throw ImagePolicy.invalid }
        var pixels = 0
        for index in 0..<count {
            try Task.checkCancellation()
            guard let attrs = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = attrs[kCGImagePropertyPixelWidth] as? Int,
                  let height = attrs[kCGImagePropertyPixelHeight] as? Int,
                  (1...ImagePolicy.maxDimension).contains(width), (1...ImagePolicy.maxDimension).contains(height)
            else { throw ImagePolicy.invalid }
            pixels += width * height
            guard pixels <= ImagePolicy.maxPixels else { throw ImagePolicy.invalid }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: ImagePolicy.previewDimension,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw ImagePolicy.invalid }
        return source
    }
}
