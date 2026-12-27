import Foundation
import IsleCore
import IsleStorage

extension Source {
    var supportsRecognition: Bool { attachmentKind == .pdf || attachmentKind == .image }
}

enum OCRScope: Hashable, Sendable {
    case all
    case library(UUID)
    case folder(UUID, UUID)
    case document(EntryKey)
    case original(EntryKey, UUID)

    static func place(_ library: UUID?, _ folder: UUID?) -> Self {
        guard let library else { return .all }
        return folder.map { .folder(library, $0) } ?? .library(library)
    }

    var label: String {
        switch self {
        case .all: return "所有知识库"
        case .library: return "当前知识库"
        case .folder: return "当前目录及子目录"
        case .document: return "当前文档"
        case .original: return "当前原件"
        }
    }
}

struct OCRItem: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let key: EntryKey
        let source: UUID
    }
    let entry: Entry
    let source: Source
    var id: ID { ID(key: entry.id, source: source.id) }
    var digest: String { source.digest }

    func bytes() throws -> Data {
        try Task.checkCancellation()
        guard source.supportsRecognition, entry.doc.sources.contains(source) else { throw OCRRules.stale }
        let url = try LibraryStore.sourceURL(source, in: entry.library)
        try Task.checkCancellation()
        return try LibraryStore.attachmentPreviewBytes(at: url, for: source)
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || source.name.localizedCaseInsensitiveContains(query)
            || entry.doc.title.localizedCaseInsensitiveContains(query)
            || entry.libraryName.localizedCaseInsensitiveContains(query)
    }
}

/// Keep every document reference for navigation. A batch schedules each content digest once.
struct OCRInventory: Sendable {
    let id = UUID()
    private(set) var items = [OCRItem]()
    private(set) var counts = [String: Int]()
    private var positions = [OCRItem.ID: Int]()
    private var libraries = [UUID: Library]()
    var digests: Set<String> { Set(counts.keys) }

    init(_ shelves: [Shelf] = []) throws {
        for shelf in shelves {
            try Task.checkCancellation()
            guard libraries[shelf.id] == nil, shelf.library.documents.count <= Policy.maxTopics else { throw OCRRules.stale }
            libraries[shelf.id] = shelf.library
            for doc in shelf.library.documents {
                try Task.checkCancellation()
                guard doc.sources.count <= Policy.maxFiles else { throw OCRRules.stale }
                for source in doc.sources where source.supportsRecognition {
                    let entry = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
                    let item = OCRItem(entry: entry, source: source)
                    guard positions[item.id] == nil else { throw OCRRules.stale }
                    positions[item.id] = items.count
                    items.append(item)
                    counts[source.digest, default: .zero] += 1
                }
            }
        }
    }

    subscript(id: OCRItem.ID) -> OCRItem? { positions[id].map { items[$0] } }

    func contents(_ scope: OCRScope) -> [OCRItem] {
        switch scope {
        case .all: return items
        case .library(let id): return items.filter { $0.id.key.library == id }
        case .folder(let id, let folder):
            guard let library = libraries[id],
                  library.folders.contains(where: { $0.id == folder }) else { return [] }
            let allowed = library.descendantIDs(of: folder)
            return items.filter { $0.id.key.library == id && $0.entry.doc.folderID.map(allowed.contains) == true }
        case .document(let key): return items.filter { $0.entry.id == key }
        case .original(let key, let source): return self[OCRItem.ID(key: key, source: source)].map { [$0] } ?? []
        }
    }

    func batch(_ selection: [OCRItem.ID], version: UUID) throws -> [OCRItem] {
        guard version == id, !selection.isEmpty, selection.count <= items.count else { throw OCRRules.stale }
        var unique = Set<String>()
        return try selection.compactMap { key in
            guard let item = self[key] else { throw OCRRules.stale }
            return unique.insert(item.digest).inserted ? item : nil
        }
    }
}

enum OCRRules {
    static let stale = Problem("原件或知识库已变化，请刷新后重新选择。")
    static let memoCapacity = Policy.maxTopics * Policy.maxFiles
    static let invalidQuery = "搜索词含控制字符或超过 \(Policy.maxQuery) 个字符。"
    static let failure = Problem("本机识别结果与所选原件不符，已停止写入。")
    static let emptyImage = "未识别到文字"
    static let emptyPDF = "没有新增文字，已有文字层的页面会跳过"
    static let label = "识别文字"
    static func page(_ number: Int) -> String { PDFPageLabel.format(number) }
}

struct OCRIndex: Sendable {
    var records = [String: OCRRecord]()

    subscript(source: Source) -> OCRRecord? {
        guard let record = records[source.digest], record.digest == source.digest,
              source.attachmentKind == record.kind else { return nil }
        return record
    }

    func hasPages(_ document: Document) -> Bool {
        !records.isEmpty && document.sources.contains { self[$0]?.pages.isEmpty == false }
    }
}

/// A per-query memo, separate from the portable library and SQLite. Repeated
/// originals share the lookup, but the hit always uses this document's source ID.
struct OCRLookup {
    private struct Key: Hashable {
        let digest: String
        let term: String
    }
    private enum Result {
        case noneFound
        case found(OCRPage, Range<String.Index>)
    }
    let index: OCRIndex
    private var memo = [Key: Result]()
    init(_ index: OCRIndex = .init()) { self.index = index }

    mutating func find(_ term: String, in doc: Document) -> (Source, OCRPage, Range<String.Index>)? {
        guard !term.isEmpty, !index.records.isEmpty else { return nil }
        for source in doc.sources {
            guard !Task.isCancelled else { return nil }
            guard let record = index[source], !record.pages.isEmpty else { continue }
            let key = Key(digest: record.digest, term: term)
            if let prior = memo[key] {
                if case .found(let page, let range) = prior { return (source, page, range) }
                continue
            }
            for page in record.pages {
                guard !Task.isCancelled else { return nil }
                if let range = page.text.range(of: term, options: .caseInsensitive, locale: .current) {
                    if memo.count < OCRRules.memoCapacity { memo[key] = .found(page, range) }
                    return (source, page, range)
                }
            }
            if memo.count < OCRRules.memoCapacity { memo[key] = .noneFound }
        }
        return nil
    }
}

struct OCRFocus: Hashable, Sendable {
    let sourceID: UUID
    let digest: String
    let page: Int
    let term: String

    init?(source: Source, index: OCRIndex) {
        guard let first = index[source]?.pages.first else { return nil }
        sourceID = source.id
        digest = source.digest
        page = first.number
        term = ""
    }

    init?(_ hit: SearchHit?, entry: Entry, index: OCRIndex) {
        guard let hit, let number = hit.recognizedPage, hit.segmentIndex == nil,
              let source = entry.doc.sources.first(where: { $0.id == hit.sourceID }),
              let page = index[source]?.pages.first(where: { $0.number == number }),
              !hit.term.isEmpty, ReadingPolicy.query(hit.term) == hit.term,
              page.text.localizedCaseInsensitiveContains(hit.term) else { return nil }
        sourceID = source.id
        digest = source.digest
        self.page = number
        term = hit.term
    }
}
