import Foundation
import IsleCore

/// Only the fields defined here may leave the process. Never serialize a Library or a grant.
enum ToolResult {
    static let library = ToolField.library.rawValue, folder = ToolField.folder.rawValue
    static let parent = ToolField.parent.rawValue, topic = ToolField.topic.rawValue
    static let source = ToolField.source.rawValue, segment = ToolField.segment.rawValue
    static let revision = ToolField.revision.rawValue, offset = ToolField.offset.rawValue
    static let name = "name", count = "count", title = "title", path = "folder_path", tags = "tags", link = "link"
    static let folderCount = "folder_count", topicCount = "topic_count", sourceCount = "source_count"
    static let imageCount = "image_count", imagePreview = "image_preview", markdownPath = "markdown_path"
    static let width = "width", height = "height", mime = "mime_type"
    static let truncated = "folder_path_truncated", attributes = "attributes", omitted = "attributes_omitted"
    static let sources = "sources", segments = "segments", locator = "locator", text = "text"
    static let items = "items", total = "total", unavailable = "unavailable_libraries", next = "next_offset"
    static let field = "matched_field", excerpt = "excerpt", sourceName = "source_name"
    static let attributeName = "attribute_name", attributeValue = "attribute_value"
    static let modified = "modified_at"

    static func encode(_ object: Object) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: ToolLimits.jsonOptions)
    }

    static func summary(_ book: Library) -> Object {
        [library: book.id.uuidString, revision: book.revision.uuidString, name: book.name,
         count: book.documents.count, folderCount: book.folders.count]
    }

    static func sourceDetails(_ original: Source) -> Object {
        [source: original.id.uuidString, name: original.name, segments: original.segments.count]
    }

    static func directory(_ doc: Document, imagePreviews: Bool) -> [Object] {
        let references = NoteImage.referenced(in: doc.body)
        return doc.sources.map { original in
            var item = sourceDetails(original)
            if NoteImage.isImage(original.name) {
                item[imagePreview] = imagePreviews
                if let path = NoteImage.path(for: original), references.contains(path) {
                    item[markdownPath] = path
                }
            }
            return item
        }
    }

    static func imageDetails(_ preview: ImagePreview, original: AuthorizedImage,
                             book: UUID, document: UUID, attachment: UUID) throws -> Data {
        try encode([library: book.uuidString, topic: document.uuidString, source: attachment.uuidString,
                    revision: original.revision.uuidString, name: original.name,
                    link: Policy.documentLink(library: book, document: document),
                    width: preview.width, height: preview.height, mime: preview.mimeType])
    }
}

private typealias Key = ToolResult

struct ToolPage {
    private let offset: Int
    private let limit: Int?
    private var rows = [Object]()
    private var total = 0
    var skipped = 0
    var revision: UUID?

    init(_ args: ToolArguments, tool: LibraryTool) {
        offset = args.offset
        limit = tool == .libraries ? nil : args.limit
    }

    /// Keep a single page in memory, but count every match so that total is exact.
    mutating func append(_ row: () throws -> Object) rethrows {
        if total >= offset && rows.count < (limit ?? Int.max) { rows.append(try row()) }
        total += 1
    }

    func encoded() throws -> Data {
        guard offset <= total else { throw ToolFailure.range }
        var page = rows
        while true {
            try Task.checkCancellation()
            var result: Object = [Key.items: page, Key.total: total, Key.unavailable: skipped]
            if let revision { result[Key.revision] = revision.uuidString }
            let end = offset + page.count
            if end < total { result[Key.next] = end }
            let bytes = try Key.encode(result)
            if bytes.count <= Policy.maxReply { return bytes }
            // Never skip a row or emit a cursor that cannot advance. Library summaries are unpaged.
            guard limit != nil, page.count > 1 else { throw ToolFailure.oversized }
            page.removeLast()
        }
    }
}

struct ToolBook {
    let book: Library
    private let folders: [UUID: LibraryFolder]

    init(_ book: Library) throws {
        self.book = book
        var byID = [UUID: LibraryFolder]()
        for folder in book.folders {
            try Task.checkCancellation()
            guard byID.updateValue(folder, forKey: folder.id) == nil else { throw ToolFailure.unavailable }
        }
        folders = byID
    }

    func appendChildren(of parent: UUID?, to page: inout ToolPage) throws {
        if let parent, folders[parent] == nil { throw ToolFailure.unavailable }
        var documentCounts = [UUID: Int]()
        var folderCounts = [UUID: Int]()
        for doc in book.documents {
            try Task.checkCancellation()
            if let folder = doc.folderID { documentCounts[folder, default: .zero] += 1 }
        }
        for folder in book.folders {
            try Task.checkCancellation()
            if let parent = folder.parentID { folderCounts[parent, default: .zero] += 1 }
        }
        for folder in book.folders {
            try Task.checkCancellation()
            guard folder.parentID == parent else { continue }
            page.append {
                [Key.library: book.id.uuidString, Key.revision: book.revision.uuidString,
                 Key.folder: folder.id.uuidString, Key.name: folder.name,
                 Key.parent: folder.parentID.map { $0.uuidString as Any } ?? NSNull(),
                 Key.topicCount: documentCounts[folder.id, default: .zero],
                 Key.folderCount: folderCounts[folder.id, default: .zero]]
            }
        }
    }

    func subtree(_ id: UUID) throws -> Set<UUID> {
        guard folders[id] != nil else { throw ToolFailure.unavailable }
        var children = [UUID: [UUID]]()
        for folder in book.folders {
            try Task.checkCancellation()
            if let parent = folder.parentID { children[parent, default: []].append(folder.id) }
        }
        var stack = [id]
        var included = Set<UUID>()
        while let current = stack.popLast() {
            try Task.checkCancellation()
            guard included.insert(current).inserted else { throw ToolFailure.unavailable }
            if let nested = children[current] { stack.append(contentsOf: nested) }
        }
        return included
    }

    func row(_ doc: Document) throws -> Object {
        var path = [String]()
        var current = doc.folderID
        while let id = current, path.count < ToolLimits.pathComponents {
            guard let folder = folders[id] else { throw ToolFailure.unavailable }
            path.append(folder.name)
            current = folder.parentID
        }
        var item: Object = [
            Key.library: book.id.uuidString, Key.revision: book.revision.uuidString,
            Key.topic: doc.id.uuidString, Key.title: doc.title, Key.tags: doc.tags,
            Key.link: Policy.documentLink(library: book.id, document: doc.id),
            Key.folder: doc.folderID.map { $0.uuidString as Any } ?? NSNull(),
            Key.path: Array(path.reversed()), Key.sourceCount: doc.sources.count
        ]
        if current != nil { item[Key.truncated] = true }
        let images = doc.sources.count { NoteImage.isImage($0.name) }
        if images > 0 { item[Key.imageCount] = images }
        return item
    }

    func detail(_ args: ToolArguments, tool: LibraryTool, imagePreviews: Bool) throws -> Data {
        guard let doc = book.documents.first(where: { $0.id == args.id(.topic) }) else {
            throw ToolFailure.unavailable
        }
        var item = try row(doc)
        let text: String
        if tool == .topic {
            text = doc.body
            item[Key.sources] = Key.directory(doc, imagePreviews: imagePreviews)
            item[Key.attributes] = doc.attributes
        } else {
            guard let source = doc.sources.first(where: { $0.id == args.id(.source) }) else {
                throw ToolFailure.unavailable
            }
            guard let index = args.segment, index > 0, index <= source.segments.count else {
                throw ToolFailure.range
            }
            let segment = source.segments[index - 1]
            text = segment.text
            item.merge(Key.sourceDetails(source), uniquingKeysWith: { _, value in value })
            item[Key.segment] = index
            item[Key.locator] = segment.locator
        }
        let scalars = text.unicodeScalars
        let count = scalars.count
        guard args.offset <= count else { throw ToolFailure.range }
        let remaining = scalars.dropFirst(args.offset)
        item[Key.offset] = args.offset
        var length = min(args.length, count - args.offset)
        while true {
            try Task.checkCancellation()
            let end = args.offset + length
            item[Key.text] = String(remaining.prefix(length))
            item[Key.next] = end < count ? end : nil
            let bytes = try Key.encode(item)
            if bytes.count <= Policy.maxReply { return bytes }
            // Keep the entire source directory and at least one scalar when text remains.
            if length > 1 {
                length /= 2
            } else if item.removeValue(forKey: Key.attributes) != nil {
                item[Key.omitted] = true
                length = min(args.length, count - args.offset)
            } else {
                throw ToolFailure.oversized
            }
        }
    }
}

enum ToolMatch: String {
    case body, source, title, tag, attribute, filename

    /// Return an address in the same Unicode-scalar coordinate system as get_topic/get_source.
    static func annotate(_ result: inout Object, doc: Document, query: String) throws {
        func match(_ value: String, _ field: Self) -> Bool {
            guard let range = value.range(of: query, options: .caseInsensitive, locale: .current) else { return false }
            let scalars = value.unicodeScalars
            let index = scalars.distance(from: scalars.startIndex, to: range.lowerBound)
            let start = max(0, index - ToolLimits.beforeMatch)
            result[Key.field] = field.rawValue
            result[Key.excerpt] = String(scalars.dropFirst(start).prefix(Policy.excerptLength))
            if field == .body || field == .source { result[Key.offset] = start }
            return true
        }

        if match(doc.body, .body) { return }
        for original in doc.sources {
            for (index, part) in original.segments.enumerated() {
                try Task.checkCancellation()
                guard match(part.text, .source) else { continue }
                result[Key.source] = original.id.uuidString
                result[Key.sourceName] = original.name
                result[Key.segment] = index + 1
                result[Key.locator] = part.locator
                return
            }
        }
        if match(doc.title, .title) || doc.tags.contains(where: { match($0, .tag) }) { return }
        for (key, value) in doc.attributes.sorted(by: { $0.key < $1.key }) {
            if match(key, .attribute) || match(value, .attribute) {
                result[Key.attributeName] = key
                result[Key.attributeValue] = value
                return
            }
        }
        for original in doc.sources where match(original.name, .filename) {
            result[Key.source] = original.id.uuidString
            result[Key.sourceName] = original.name
            result[Key.segments] = original.segments.count
            return
        }
        throw ToolFailure.unavailable
    }
}
