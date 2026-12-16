import Foundation
import CryptoKit
import PDFKit

enum LibraryFormat {
    static let wiki = "Wiki"
    static let markdownExtension = "md"
    static let filenamePrefixBytes = 150
    static let maxLibrarySegments = 250_000
    static let digestAlphabet = Set("0123456789abcdef".utf8)
    static let maxDate = Date.distantFuture
    static let minDate = Date.distantPast
    static let titleSeparator = "\n\n"
    static let bodyTerminator = "\n"
    static let citationPrefix = "\n### 来源 "
    static let badText = CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines)
    static let safeTitle = CharacterSet.alphanumerics.union(.init(charactersIn: "_- "))
    static let pdfMagic = Data("%PDF-".utf8)
    private enum PDFPolicy {
        static let minimumSide: CGFloat = 1
        static let maximumSide: CGFloat = 14_400
        static let quarterTurn = 90
        static let invalid = Problem("PDF 无效、需要密码、超过 \(Policy.maxPages) 页或超出单份容量上限。")
        static let protectedScan = Problem("加密 PDF 不支持扫描页导入或本机文字识别。")
        static let unreadable = Problem("无法读取 PDF 页面或页面尺寸无效。")
        static let cannotRender = Problem("PDF 页面尺寸或旋转角度不支持本机文字识别。")
    }
    static let invalid = Problem("知识库格式、标识或版本无效。")
    static let changed = Problem("知识库或文件有外部改动，请保留当前内容，重新加载或核对原件。")
    static let empty = Problem("正文不能为空，请输入内容或添加资料。")

    static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func validDigest(_ value: String) -> Bool {
        value.utf8.count == SHA256.byteCount * 2 && value.utf8.allSatisfy(digestAlphabet.contains)
    }

    static func validateName(_ name: String, file: Bool = false) throws {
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

    static func checkBody(_ body: String, hasSources: Bool) throws {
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

    static func segments(_ bytes: Data, ext: String) throws -> [Segment] {
        try Task.checkCancellation()
        let suffix = ext.lowercased()
        if let segments = try AttachmentFormat.segments(bytes, ext: suffix) { return segments }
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
                    if let text = page.string { try add(text, at: "第 \(index + 1) 页") }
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

    struct Manifest: Codable {
        static func validated(_ data: Data) throws -> Self {
            guard data.count <= Policy.maxManifest, let value = try? JSONDecoder().decode(Self.self, from: data)
            else { throw invalid }
            try value.validate()
            return value
        }

        var schema = Policy.schema
        let id: UUID
        var name: String
        var revision: UUID
        var documents: [Page]
        var folders: [LibraryFolder]?
        var folderRecovery: FolderRecovery?
        var wikiSlots: [String: WikiSlot]?

        var hierarchical: Bool { schema == Policy.hierarchicalSchema }

        var hasDetails: Bool {
            folderRecovery != nil || hierarchy.contains { $0.profile != nil } ||
                documents.contains { $0.attributes != nil || $0.position != nil || $0.references != nil }
        }

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(self)
            guard data.count <= Policy.maxManifest else { throw Organization.manifestTooLarge }
            return data
        }

        func validate() throws {
            guard schema >= Policy.enrichedSchema || !hasDetails else { throw invalid }
            guard schema >= Policy.attachmentSchema || !hasModernAttachments else { throw invalid }
            guard schema >= Policy.scanSchema || !hasImageOnlyPDF else { throw invalid }
            switch schema {
            case Policy.schema:
                guard folders == nil, documents.allSatisfy({ $0.folderID == nil && $0.tags == nil }) else { throw invalid }
            case Policy.organizationSchema, Policy.enrichedSchema, Policy.attachmentSchema, Policy.scanSchema, Policy.hierarchicalSchema:
                guard folders != nil else { throw invalid }
            default: throw invalid
            }
            guard documents.count <= Policy.maxTopics else { throw invalid }
            try validateName(name)
            let tree = try Organization.Tree(hierarchy)
            var ids = Set(hierarchy.map(\.id))
            var versions = Set<UUID>()
            var scanMarkers = [String: Bool]()
            for page in documents {
                guard ids.insert(page.id).inserted, versions.insert(page.version).inserted,
                      page.modified >= minDate, page.modified <= maxDate,
                      page.sources.count <= Policy.maxFiles, (0...Policy.maxRecord).contains(page.bodyBytes) else { throw invalid }
                try validateName(page.title)
                try tree.require(page.folderID)
                if let tags = page.tags { guard try Organization.tags(tags) == tags else { throw invalid } }
                if let fields = page.attributes { try Details.validateAttributes(fields) }
                if let rank = page.position, !Details.documentRanks.contains(rank) { throw invalid }
                if let links = page.references {
                    guard links.count <= Policy.maxReferences, !links.values.contains(page.id) else { throw invalid }
                    for name in links.keys { try Details.validate(name, label: "链接标题", limit: Policy.maxName) }
                }
                var seen = Set<String>()
                for source in page.sources {
                    guard ids.insert(source.id).inserted, seen.insert(source.digest).inserted else { throw invalid }
                    try source.validate()
                    if source.ext == Policy.pdfExtension {
                        let scan = source.imageOnlyPDF == true
                        if let prior = scanMarkers.updateValue(scan, forKey: source.digest), scan != prior {
                            throw invalid
                        }
                    }
                }
            }
            try validateFolderRecovery()
            if let wikiSlots {
                guard hierarchical, wikiSlots.count <= documents.count else { throw invalid }
                let keys = Set(documents.map { $0.id.uuidString })
                for (id, slot) in wikiSlots {
                    guard keys.contains(id) else { throw invalid }
                    try slot.validate()
                }
            }
        }
    }

    struct Original: Codable {
        let id: UUID
        let name: String
        let digest: String
        // Omit this key on all existing formats. A mixed PDF has a text layer
        // somewhere in the document and remains readable in legacy libraries.
        let imageOnlyPDF: Bool?

        init(_ source: Source) {
            id = source.id
            name = source.name
            digest = source.digest
            let suffix = (source.name as NSString).pathExtension.lowercased()
            imageOnlyPDF = suffix == Policy.pdfExtension && source.segments.isEmpty ? true : nil
        }

        var ext: String { (name as NSString).pathExtension.lowercased() }
        var path: String { "\(Policy.originals)/\(digest).\(ext)" }

        func validate() throws {
            try validateName(name, file: true)
            guard validDigest(digest) else { throw invalid }
            if let imageOnlyPDF {
                guard imageOnlyPDF, ext == Policy.pdfExtension else { throw invalid }
            }
        }

        func validateTextLayer(_ parts: [Segment]) throws {
            if ext == Policy.pdfExtension, parts.isEmpty != (imageOnlyPDF == true) {
                throw Problem("PDF 文字层与知识库格式标记不一致。")
            }
        }
    }

    struct Page: Codable {
        let id: UUID
        let title: String
        let modified: Date
        let version: UUID
        let digest: String
        let bodyBytes: Int
        let sources: [Original]
        var folderID: UUID?
        var tags: [String]?
        var attributes: [String: String]?
        var references: [String: UUID]?
        var position: Int?

        init(_ document: Document, markdown: Data) {
            id = document.id
            title = document.title
            modified = document.modified
            version = UUID()
            digest = sha(markdown)
            bodyBytes = document.body.utf8.count
            sources = document.sources.map(Original.init)
            folderID = document.folderID
            tags = document.tags.isEmpty ? nil : document.tags
            attributes = document.attributes.isEmpty ? nil : document.attributes
            references = document.references.isEmpty ? nil : document.references
            position = document.position
        }

        // No filesystem paths are accepted from the manifest.
        var path: String {
            var stem = ""
            for scalar in title.precomposedStringWithCanonicalMapping.unicodeScalars {
                let part = safeTitle.contains(scalar) ? String(scalar) : "_"
                guard stem.utf8.count + part.utf8.count <= filenamePrefixBytes else { break }
                stem += part
            }
            return "\(wiki)/\(stem)-\(version.uuidString).\(markdownExtension)"
        }

        func body(in bytes: Data) throws -> String {
            let prefix = Self.prefix(title)
            let footer = bytes.dropFirst(prefix.count + bodyBytes)
            let validFooter = sources.isEmpty
                ? footer.elementsEqual(bodyTerminator.utf8)
                : footer.starts(with: (bodyTerminator + citationPrefix).utf8)
            guard validFooter, sha(bytes) == digest, bytes.starts(with: prefix),
                  let body = String(data: bytes.dropFirst(prefix.count).prefix(bodyBytes), encoding: .utf8)
            else { throw changed }
            try checkBody(body, hasSources: !sources.isEmpty)
            return body
        }

        private static func prefix(_ name: String) -> Data {
            Data("# \(name)\(titleSeparator)".utf8)
        }

        static func markdown(_ document: Document) throws -> Data {
            var bytes = prefix(document.title)
            bytes.append(contentsOf: (document.body + bodyTerminator).utf8)
            for (index, source) in document.sources.enumerated() {
                let label = source.name.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
                let link = "../" + Original(source).path
                let header = "\(citationPrefix)\(index + 1) · [\(label)](\(link))\n\n"
                bytes.append(contentsOf: header.utf8)
                for segment in source.segments.prefix(Policy.pointsPerSource) {
                    // Indented code blocks keep imported links or image markup inert in Markdown readers.
                    let snippet = segment.text.prefix(Policy.excerptLength).split(whereSeparator: \.isNewline).joined(separator: " ")
                    bytes.append(contentsOf: "    \(segment.locator)   \(snippet)\n".utf8)
                }
            }
            guard bytes.count <= Policy.maxRecord else { throw Problem("专题生成结果过长。") }
            return bytes
        }
    }
}
