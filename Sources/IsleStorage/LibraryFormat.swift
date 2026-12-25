import Foundation
import IsleCore

extension Policy {
    package static let manifest = "paperisle.json"
    static let schema = 1
    static let organizationSchema = 2
    static let enrichedSchema = 3
    static let attachmentSchema = 4
    static let scanSchema = 5
    static let hierarchicalSchema = 6
}

extension LibraryFormat {
    static let wiki = "Wiki"
    static let markdownExtension = "md"
    static let filenamePrefixBytes = 150
    static let maxLibrarySegments = 250_000
    static let maxDate = Date.distantFuture
    static let minDate = Date.distantPast
    static let titleSeparator = "\n\n"
    static let bodyTerminator = "\n"
    static let citationPrefix = "\n### 来源 "
    static let safeTitle = CharacterSet.alphanumerics.union(.init(charactersIn: "_- "))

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
                if let raw = page.recoveryHeader {
                    let parsed = try MarkdownHeader(raw)
                    guard parsed.body.isEmpty, parsed.id == page.id else { throw invalid }
                }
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
            try validateOriginal(name: name, digest: digest)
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
        var sources: [Original]
        var folderID: UUID?
        var tags: [String]?
        var attributes: [String: String]?
        var references: [String: UUID]?
        var position: Int?
        /// Only private recovery copies carry external front matter.
        var recoveryHeader: String?

        init(_ document: Document, markdown: Data, version: UUID = UUID()) {
            id = document.id
            title = document.title
            modified = document.modified
            self.version = version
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
