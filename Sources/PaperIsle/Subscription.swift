import Foundation
import CryptoKit
import IsleCore

/// Only immutable IDs, last known titles and content fingerprints enter desktop.json.
struct LibraryBaseline: Codable, Sendable {
    let libraryID: UUID
    private let items: [Item]

    /// Refreshing an unchanged revision also creates a new session. Never persisted.
    let sessionID = UUID()
    private static let maxTracked = Policy.maxTopics + Policy.maxTopics
    private static let maxChanges = maxTracked + Policy.maxTopics

    private struct Item: Codable, Sendable {
        let id: UUID
        let title: String
        let fingerprint: Data
    }

    struct Change: Identifiable, Sendable {
        enum Kind: String, Sendable, CaseIterable {
            case added = "新增", modified = "修改", removed = "移除"
        }
        let id: UUID
        let title: String
        let previous: String?
        let kind: Kind
    }

    // A full replacement can temporarily require retaining all previous titles while
    // acknowledging new documents. Leave the original bounded array readable by older clients.
    private enum CodingKeys: CodingKey { case libraryID, items, overflow }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(libraryID, forKey: .libraryID)
        try container.encode(Array(items.prefix(Policy.maxTopics)), forKey: .items)
        if items.count > Policy.maxTopics {
            try container.encode(Array(items.dropFirst(Policy.maxTopics)), forKey: .overflow)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        libraryID = try container.decode(UUID.self, forKey: .libraryID)
        let primary = try container.decode([Item].self, forKey: .items)
        let overflow = try container.decodeIfPresent([Item].self, forKey: .overflow) ?? []
        guard primary.count <= Policy.maxTopics, overflow.count <= Policy.maxTopics,
              overflow.isEmpty || primary.count == Policy.maxTopics else { throw Problem("订阅记录数量异常。") }
        items = primary + overflow
        guard Set(items.map(\.id)).count == items.count else { throw Problem("订阅记录存在重复文档。") }
        for item in items { try Self.validate(item) }
    }

    private static func validate(_ item: Item) throws {
        guard item.fingerprint.count == SHA256.byteCount,
              item.title.utf8.count <= Policy.maxName * MemoryLayout<Unicode.Scalar>.size,
              try item.title.checked("文档标题", limit: Policy.maxName) == item.title else {
            throw Problem("订阅记录格式无效。")
        }
    }

    init(_ library: Library) {
        libraryID = library.id
        let paths = Self.pathDigests(library.folders)
        items = library.documents.map { Self.item($0, paths: paths) }
    }

    private init(libraryID: UUID, items: [Item]) {
        self.libraryID = libraryID
        self.items = items
    }

    private static func item(_ doc: Document, paths: [UUID: Data]) -> Item {
        Item(id: doc.id, title: doc.title, fingerprint: digest(doc, path: doc.folderID.flatMap { paths[$0] }))
    }

    /// Selections must match unread documents exactly. Removed entries drop their stored title.
    /// Hash only selected live documents, even when the shelf contains thousands of notes.
    func acknowledging(_ ids: Set<UUID>, in library: Library) throws -> LibraryBaseline {
        guard library.id == libraryID, !ids.isEmpty, ids.count <= Self.maxChanges,
              library.documents.count <= Policy.maxTopics,
              Set(library.documents.map(\.id)).count == library.documents.count else {
            throw Problem("订阅范围或文档记录无效，请刷新知识库。")
        }
        var unread = Dictionary(items.filter { ids.contains($0.id) }.map { ($0.id, $0.fingerprint) },
                                uniquingKeysWith: { a, _ in a })
        let selected = library.documents.filter { ids.contains($0.id) }
        let paths = selected.isEmpty ? [:] : Self.pathDigests(library.folders)
        var merged = items.filter { !ids.contains($0.id) }
        guard merged.count + selected.count <= Self.maxTracked else {
            throw Problem("已读记录已满，请先处理已移除的文档，或将本库全部标为已读。")
        }
        for doc in selected {
            let item = Self.item(doc, paths: paths)
            try Self.validate(item)
            guard unread.removeValue(forKey: item.id) != item.fingerprint else {
                throw Problem("所选更新已读，请重新查看列表。")
            }
            merged.append(item)
        }
        // The remaining IDs existed in the baseline and are absent in the current library.
        guard selected.count + unread.count == ids.count else {
            throw Problem("所选更新已失效，请刷新知识库。")
        }
        return Self(libraryID: libraryID, items: merged)
    }

    // Length prefixes distinguish field boundaries. Source digests describe the verified original
    // bytes, avoiding a second pass through every extracted PDF paragraph during a UI refresh.
    static func digest(_ doc: Document, path: Data?) -> Data {
        var hash = SHA256()
        func add(_ text: String) {
            withUnsafeBytes(of: UInt64(text.utf8.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(text.utf8))
        }
        add(doc.title)
        add(doc.body)
        add(String(doc.modified.timeIntervalSinceReferenceDate.bitPattern))
        add(doc.folderID?.uuidString ?? "")
        add(path?.base64EncodedString() ?? "")
        add(doc.position.map(String.init) ?? "")
        add(String(doc.tags.count))
        for tag in doc.tags { add(tag) }
        add(String(doc.attributes.count))
        for (key, value) in doc.attributes.sorted(by: { $0.key < $1.key }) { add(key); add(value) }
        add(String(doc.references.count))
        for (key, value) in doc.references.sorted(by: { $0.key < $1.key }) { add(key); add(value.uuidString) }
        for source in doc.sources { add(source.id.uuidString); add(source.name); add(source.digest) }
        return Data(hash.finalize())
    }

    // Include ancestors so a moved or renamed folder also updates its descendants.
    private static func pathDigests(_ folders: [LibraryFolder]) -> [UUID: Data] {
        let rows = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var paths = [UUID: Data]()
        for folder in folders where paths[folder.id] == nil {
            var route = [LibraryFolder]()
            var seen = Set<UUID>()
            var next: UUID? = folder.id
            while let id = next, paths[id] == nil, let row = rows[id], seen.insert(id).inserted {
                route.append(row)
                next = row.parentID
            }
            for row in route.reversed() {
                var hash = SHA256()
                if let parent = row.parentID, let path = paths[parent] { hash.update(data: path) }
                hash.update(data: Data(row.id.uuidString.utf8))
                hash.update(data: Data(row.name.utf8))
                paths[row.id] = Data(hash.finalize())
            }
        }
        return paths
    }

    func changeCount(in library: Library) -> Int { changes(in: library).count }

    func changes(in library: Library) -> [Change] {
        guard library.id == libraryID else { return [] }
        var prior = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var output = [Change]()
        for item in Self(library).items {
            let old = prior.removeValue(forKey: item.id)
            guard old?.fingerprint != item.fingerprint else { continue }
            output.append(Change(id: item.id, title: item.title, previous: old?.title == item.title ? nil : old?.title,
                                 kind: old == nil ? .added : .modified))
        }
        for item in items where prior[item.id] != nil {
            output.append(Change(id: item.id, title: item.title, previous: nil, kind: .removed))
        }
        return output
    }
}
