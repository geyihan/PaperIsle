import Foundation
import CryptoKit
import PDFKit

/// Stateless validation and extraction shared by storage, search and editing.
package enum LibraryFormat {
    static let digestAlphabet = Set("0123456789abcdef".utf8)
    static let badText = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)
    package static let pdfMagic = Data("%PDF-".utf8)
    private enum PDFPolicy {
        static let minimumSide: CGFloat = 1
        static let maximumSide: CGFloat = 14_400
        static let quarterTurn = 90
        static let invalid = Problem("PDF 无效、需要密码、超过 \(Policy.maxPages) 页或超出单份容量上限。")
        static let protectedScan = Problem("加密 PDF 不支持扫描页导入或本机文字识别。")
        static let unreadable = Problem("无法读取 PDF 页面或页面尺寸无效。")
        static let cannotRender = Problem("PDF 页面尺寸或旋转角度不支持本机文字识别。")
    }
    package static let invalid = Problem("知识库格式、标识或版本无效。")
    package static let changed = Problem("知识库或文件有外部改动，请保留当前内容，重新加载或核对原件。")
    static let empty = Problem("正文不能为空，请输入内容或添加资料。")

    /// The immutable bytes and their validation travel together between storage and renderers.
    package struct VerifiedOriginal {
        package let bytes: Data

        package init(_ bytes: Data, matching digest: String) throws {
            guard bytes.count <= Policy.maxBytes, LibraryFormat.validDigest(digest),
                  LibraryFormat.sha(bytes) == digest else { throw LibraryFormat.changed }
            self.bytes = bytes
        }
    }

    package static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    package static func validDigest(_ value: String) -> Bool {
        value.utf8.count == SHA256.byteCount * 2 && value.utf8.allSatisfy(digestAlphabet.contains)
    }

    package static func validateName(_ name: String, file: Bool = false) throws {
        let limit = file ? Policy.maxFileName : Policy.maxName
        guard name.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size,
              try name.checked(file ? "文件名" : "名称", limit: limit) == name else {
            throw Problem("名称包含首尾空格或长度超限。")
        }
        if file {
            guard !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
                  Policy.extensions.contains((name as NSString).pathExtension.lowercased()) else {
                throw Problem(AttachmentFormat.supported)
            }
        }
    }

    package static func checkBody(_ body: String, hasSources: Bool) throws {
        guard body.utf8.count <= Policy.maxRecord, body.count <= Policy.maxNote,
              body.rangeOfCharacter(from: badText) == nil else {
            throw Problem("正文含非法控制字符或超过 \(Policy.maxNote) 个字符。")
        }
        guard hasSources || !body.clean.isEmpty else { throw empty }
    }

    static func pdfDocument(_ bytes: Data) throws -> PDFDocument {
        try Task.checkCancellation()
        // Older libraries may contain an encrypted PDF that PDFKit opens
        // without a password. Keep direct text access, never try to unlock it.
        guard bytes.count <= Policy.maxBytes, bytes.starts(with: pdfMagic),
              let pdf = PDFDocument(data: bytes), !pdf.isLocked,
              (1...Policy.maxPages).contains(pdf.pageCount) else { throw PDFPolicy.invalid }
        return pdf
    }

    static func pdfPage(_ document: PDFDocument, at index: Int, forRendering: Bool = false) throws -> PDFPage {
        try Task.checkCancellation()
        if forRendering && document.isEncrypted { throw PDFPolicy.protectedScan }
        guard !document.isLocked, (1...Policy.maxPages).contains(document.pageCount),
              (0..<document.pageCount).contains(index), let page = document.page(at: index)
        else { throw PDFPolicy.unreadable }
        for box in [PDFDisplayBox.mediaBox, .cropBox] {
            let bounds = page.bounds(for: box)
            guard !bounds.isNull, !bounds.isInfinite, bounds.origin.x.isFinite, bounds.origin.y.isFinite,
                  bounds.size.width.isFinite, bounds.size.height.isFinite,
                  bounds.size.width > .zero, bounds.size.height > .zero else { throw PDFPolicy.unreadable }
            if forRendering {
                let sides = PDFPolicy.minimumSide...PDFPolicy.maximumSide
                guard sides.contains(bounds.size.width), sides.contains(bounds.size.height),
                      abs(bounds.origin.x) <= PDFPolicy.maximumSide, abs(bounds.origin.y) <= PDFPolicy.maximumSide,
                      page.rotation.isMultiple(of: PDFPolicy.quarterTurn) else { throw PDFPolicy.cannotRender }
            }
        }
        return page
    }

    package static func segments(_ bytes: Data, ext: String,
                                 origin: AttachmentFormat.Origin = .newImport) throws -> [Segment] {
        try Task.checkCancellation()
        let suffix = ext.lowercased()
        if let segments = try AttachmentFormat.segments(bytes, ext: suffix, origin: origin) { return segments }
        var result: [Segment] = []
        var characters = 0
        var extractedBytes = 0
        func add(_ original: String, at location: String) throws {
            let text = original.clean
            guard !text.isEmpty else { return }
            extractedBytes += text.utf8.count
            characters += text.count
            guard extractedBytes <= Policy.maxRecord, characters <= Policy.maxText, result.count < Policy.maxSegments else {
                throw Problem("资料长度超限，请拆分为较小文件（每份最多 \(Policy.maxText) 字或 \(Policy.maxSegments) 段）。")
            }
            result.append(Segment(locator: location, text: text))
        }
        if suffix == Policy.pdfExtension {
            let pdf = try pdfDocument(bytes)
            for index in 0..<pdf.pageCount {
                try autoreleasepool {
                    let page = try pdfPage(pdf, at: index)
                    if let text = page.string { try add(text, at: PDFPageLabel.format(index + PDFPageLabel.first)) }
                }
            }
            // An intact PDF may consist entirely of page images. OCR is an
            // explicit local operation and never becomes part of this array.
            if result.isEmpty && pdf.isEncrypted { throw PDFPolicy.protectedScan }
            return result
        } else {
            guard bytes.count <= Policy.maxRecord, var text = String(data: bytes, encoding: .utf8),
                  !bytes.starts(with: pdfMagic) else { throw Problem("需要 UTF-8 文本，且大小不能超过 \(Policy.maxRecord) 字节。") }
            if text.first == "\u{feff}" { text.removeFirst() }
            guard text.rangeOfCharacter(from: badText) == nil else { throw Problem("文件含二进制数据或非法控制字符。") }
            var lineNumber = 0
            var parseError: Error?
            text.enumerateLines { line, stop in
                lineNumber += 1
                do { try add(line, at: "第 \(lineNumber) 行") }
                catch { parseError = error; stop = true }
            }
            if let parseError { throw parseError }
        }
        guard !result.isEmpty else { throw Problem("文本资料没有可读文字。") }
        return result
    }

    package static func validateOriginal(name: String, digest: String) throws {
        try validateName(name, file: true)
        guard validDigest(digest) else { throw invalid }
    }
}
