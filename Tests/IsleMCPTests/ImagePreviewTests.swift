import CoreGraphics
import Darwin
import Foundation
import ImageIO
import IsleCore
import Testing
import UniformTypeIdentifiers
@testable import IsleMCP

@Suite("MCP 图片预览")
struct ImagePreviewTests {
    private enum Sample {
        static let width = 48, height = 24, bits = 8
        static let png = "图示.PNG", jpeg = "图示.jpg", tiff = "图示.tiff"
        static let marker = "TEST-CAMERA-COMMENT"
        static let orientation = CGImagePropertyOrientation.right.rawValue
        static var metadata: [CFString: Any] {
            [kCGImagePropertyOrientation: orientation,
             kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: marker],
             kCGImagePropertyGPSDictionary: [
                 kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLatitude: 1.0,
                 kCGImagePropertyGPSLongitudeRef: "E", kCGImagePropertyGPSLongitude: 1.0
             ] as [CFString: Any]]
        }
    }

    private func frame(width: Int = Sample.width, height: Int = Sample.height, noise: Bool = false) throws -> CGImage {
        let alpha: CGImageAlphaInfo = noise ? .noneSkipLast : .premultipliedLast
        let context = try #require(CGContext(data: nil, width: width, height: height,
                                             bitsPerComponent: Sample.bits, bytesPerRow: .zero,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue))
        if noise {
            let pixels = try #require(context.data)
            arc4random_buf(pixels, context.bytesPerRow * height)
        } else {
            context.setFillColor(CGColor.black)
            context.fill(CGRect(x: .zero, y: .zero, width: width / 2, height: height))
        }
        return try #require(context.makeImage())
    }

    private func encode(_ frames: [CGImage], as type: UTType = .png, metadata: [CFString: Any] = [:]) throws -> Data {
        let bytes = NSMutableData()
        let output = try #require(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, frames.count, nil))
        for frame in frames { CGImageDestinationAddImage(output, frame, metadata as CFDictionary) }
        try #require(CGImageDestinationFinalize(output))
        return bytes as Data
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, .zero, nil) as? [CFString: Any])
    }

    private func decode(_ result: ImagePreview, as type: UTType) throws -> CGImage {
        #expect(result.bytes.count <= ImagePreview.maxBytes)
        #expect(result.mimeType == type.preferredMIMEType)
        let source = try #require(CGImageSourceCreateWithData(result.bytes as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 1)
        #expect(CGImageSourceGetType(source) as String? == type.identifier)
        let image = try #require(CGImageSourceCreateImageAtIndex(source, .zero, nil))
        #expect(image.width == result.width && image.height == result.height)
        #expect(max(image.width, image.height) <= ImagePreview.maxEdge)
        return image
    }

    @Test("小图不放大，透明底的黑字在白色画布上保留")
    func transparency() throws {
        let result = try ImagePreview.make(encode([frame()]), name: Sample.png)
        let image = try decode(result, as: .png)
        #expect(image.width == Sample.width && image.height == Sample.height)
        let row = try #require(CGContext(data: nil, width: image.width, height: 1,
                                         bitsPerComponent: Sample.bits, bytesPerRow: .zero,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        row.draw(image, in: CGRect(x: .zero, y: .zero, width: image.width, height: 1))
        let pixels = try #require(row.data).assumingMemoryBound(to: UInt8.self)
        #expect(pixels[.zero] == .min)
        #expect(pixels[image.width - 1] == .max)
    }

    @Test("按相机方向旋转像素，丢弃原图 EXIF 注释和定位信息")
    func orientationAndPrivacy() throws {
        let input = try encode([frame()], as: .jpeg, metadata: Sample.metadata)
        let original = try properties(input)
        try #require(original[kCGImagePropertyGPSDictionary] != nil)
        try #require(original[kCGImagePropertyOrientation] as? UInt32 == Sample.orientation)
        let comment = try #require(original[kCGImagePropertyExifDictionary] as? [CFString: Any])
        try #require(comment[kCGImagePropertyExifUserComment] as? String == Sample.marker)
        let result = try ImagePreview.make(input, name: Sample.jpeg)
        let image = try decode(result, as: .png)
        #expect(image.width == Sample.height && image.height == Sample.width)
        let output = try properties(result.bytes)
        #expect(output[kCGImagePropertyGPSDictionary] == nil)
        // ImageIO can synthesize an EXIF dictionary for the new color space and size.
        let exif = output[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifUserComment] == nil)
        #expect(output[kCGImagePropertyOrientation] as? UInt32 != Sample.orientation)
        #expect(result.bytes.range(of: Data(Sample.marker.utf8)) == nil)
    }

    @Test("多页图片只重绘第一帧，大图按比例缩小")
    func firstFrameOnly() throws {
        let input = try encode([frame(width: 2 * ImagePreview.maxEdge, height: ImagePreview.maxEdge), frame()], as: .tiff)
        let preview = try ImagePreview.make(input, name: Sample.tiff)
        let image = try decode(preview, as: .png)
        #expect(image.width == ImagePreview.maxEdge)
        #expect(image.height * 2 == image.width)
    }

    @Test("高熵大图超出无损预算后降为有界 JPEG，结果仍能完整解码")
    func boundedJPEG() throws {
        let input = try encode([frame(width: ImagePreview.maxEdge, height: ImagePreview.maxEdge, noise: true)], as: .tiff)
        let preview = try ImagePreview.make(input, name: Sample.tiff)
        let image = try decode(preview, as: .jpeg)
        #expect(image.width == image.height)
        #expect(image.width < ImagePreview.maxEdge)
    }

    @Test("拒绝空文件、超限、损坏、扩展名错配、非图片和路径")
    func invalidInputs() throws {
        let png = try encode([frame()])
        for bytes in [Data(), Data(png.prefix(png.count / 2)), Data(repeating: .zero, count: Policy.maxBytes + 1)] {
            #expect(throws: Problem.self) { try ImagePreview.make(bytes, name: Sample.png) }
        }
        for name in ["", Sample.jpeg, "原文.txt", "图示.pdf", "../" + Sample.png] {
            #expect(throws: Problem.self) { try ImagePreview.make(png, name: name) }
        }
    }

    @Test("取消后不解码或返回图片")
    func cancellation() async throws {
        let png = try encode([frame()])
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) { try ImagePreview.make(png, name: Sample.png) }
        }.value
    }
}
