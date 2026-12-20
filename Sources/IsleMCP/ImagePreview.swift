import CoreGraphics
import Foundation
import ImageIO
import IsleCore
import UniformTypeIdentifiers

/// Only a freshly rasterized first frame may cross the MCP boundary.
struct ImagePreview {
    static let maxBytes = 768 * 1024
    static let maxEdge = 1_600
    private enum Encoding {
        static let smallerEdges = [1_280, 960, 640, 384]
        static let jpegQuality = 0.82
        static let componentBits = 8
        static let frameCount = 1
    }

    let bytes: Data
    let mimeType: String
    let width: Int
    let height: Int

    static func make(_ data: Data, name: String) throws -> Self {
        let source = try AttachmentFormat.verifiedImage(data, name: name)
        try Task.checkCancellation()
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, .zero, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw NoteImage.invalid }
        let limit = min(maxEdge, max(width, height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, .zero, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, .zero) == .statusComplete,
              image.width > .zero, image.height > .zero, max(image.width, image.height) <= limit else {
            throw NoteImage.invalid
        }
        // Keep text and line art lossless when they fit. Resize from the original
        // thumbnail for each retry, never from a previous JPEG.
        let edge = max(image.width, image.height)
        for target in [edge] + Encoding.smallerEdges.filter({ $0 < edge }) {
            try Task.checkCancellation()
            let result: Self? = try autoreleasepool {
                let bitmap = try redraw(image, edge: target)
                if target == edge, let png = try encode(bitmap, as: .png) { return png }
                return try encode(bitmap, as: .jpeg)
            }
            if let result { return result }
        }
        throw ToolFailure.oversized
    }

    private static func redraw(_ image: CGImage, edge: Int) throws -> CGImage {
        let scale = CGFloat(edge) / CGFloat(max(image.width, image.height))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: Encoding.componentBits, bytesPerRow: .zero,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw NoteImage.invalid }
        // A fresh sRGB canvas drops camera metadata, embedded profiles and hidden
        // pixels under transparency. White paper keeps transparent black text legible.
        let bounds = CGRect(x: .zero, y: .zero, width: width, height: height)
        context.setFillColor(CGColor.white)
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        guard let result = context.makeImage() else { throw NoteImage.invalid }
        return result
    }

    private static func encode(_ image: CGImage, as type: UTType) throws -> Self? {
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let mime = type.preferredMIMEType,
              let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, Encoding.frameCount, nil)
        else { throw NoteImage.invalid }
        let options: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: Encoding.jpegQuality] : [:]
        CGImageDestinationAddImage(output, image, options as CFDictionary)
        guard CGImageDestinationFinalize(output), data.length > .zero else { throw NoteImage.invalid }
        try Task.checkCancellation()
        guard data.length <= maxBytes else { return nil }
        return Self(bytes: data as Data, mimeType: mime, width: image.width, height: image.height)
    }
}
