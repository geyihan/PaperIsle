import Foundation
import CryptoKit
import OSLog
import IsleCore
import IsleStorage

enum DuplicateKind: String, CaseIterable, Sendable {
    case body = "相同正文"
    case source = "相同原件"
    case title = "相同标题"

    var explanation: String {
        switch self {
        case .body: return "仅检查非空正文，逐字节核对。附件、链接和标签可能不同。"
        case .source: return "同一份原件可以被多篇文档引用。用量按库内文件计，移除引用不一定节省空间。"
        case .title: return "标题忽略大小写。不同版本或各期报告可能同名，需核对正文和原件。"
        }
    }
}

struct DuplicateGroup: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let kind: DuplicateKind
        let identity: String
    }

    let id: ID
    let title: String
    let members: [EntryKey]
}

struct DuplicateSnapshot: Equatable, Sendable {
    let id: UUID
    let revision: UUID
    let root: URL
    let mode: AccessMode

    init(_ shelf: Shelf) {
        id = shelf.id
        revision = shelf.library.revision
        root = shelf.library.root
        mode = shelf.mode
    }
}

struct DuplicateIndex: Sendable {
    private enum Limits {
        static let minimumMembers = 2
        static let digestCharacters = SHA256.byteCount * 2
        static let hex = Set("0123456789abcdef".utf8)
        static let invalid = Problem("文档或原件信息不完整，请重新加载知识库。")
        static let changed = Problem("知识库、文档或权限已变化，请重新检查。")
    }

    let snapshots: [DuplicateSnapshot]
    let entries: [EntryKey: Entry]
    let incoming: [EntryKey: Int]
    let groups: [DuplicateKind: [DuplicateGroup]]
    var comparingLibraries: Bool { snapshots.count > 1 }

    init(_ primary: Shelf, other: Shelf? = nil) throws {
        if let other, other.id == primary.id { throw Problem("请选择另一个知识库进行对比。") }
        let shelves = [primary] + [other].compactMap { $0 }
        snapshots = shelves.map(DuplicateSnapshot.init)
        var entries = [EntryKey: Entry]()
        var incoming = [EntryKey: Int]()
        var buckets = [DuplicateGroup.ID: [EntryKey]]()
        var sourceLabels = [String: String]()
        for shelf in shelves {
            guard shelf.library.documents.count <= Policy.maxTopics else { throw Limits.invalid }
            var sourceIDs = Set<UUID>()
            for doc in shelf.library.documents {
                try Task.checkCancellation()
                let item = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
                guard entries[item.id] == nil, doc.sources.count <= Policy.maxFiles,
                      doc.references.count <= Policy.maxReferences,
                      doc.body.utf8.count <= Policy.maxRecord, doc.body.count <= Policy.maxNote,
                      doc.modified >= .distantPast, doc.modified <= .distantFuture,
                      try doc.title.checked("标题", limit: Policy.maxName) == doc.title else { throw Limits.invalid }
                entries[item.id] = item
                for target in Set(doc.references.values) where target != doc.id {
                    incoming[.init(library: shelf.id, document: target), default: 0] += 1
                }
                buckets[.init(kind: .title, identity: Organization.key(doc.title)), default: []].append(item.id)
                if !doc.body.clean.isEmpty {
                    let digest = Data(SHA256.hash(data: Data(doc.body.utf8))).base64EncodedString()
                    let id = DuplicateGroup.ID(kind: .body, identity: digest)
                    // Hashing avoids storing a second copy of every long body as a dictionary key.
                    if let key = buckets[id]?.first, let first = entries[key],
                       !first.doc.body.utf8.elementsEqual(doc.body.utf8) { throw Limits.invalid }
                    buckets[id, default: []].append(item.id)
                }
                var unique = Set<String>()
                for source in doc.sources {
                    guard sourceIDs.insert(source.id).inserted, unique.insert(source.digest).inserted,
                          source.digest.utf8.count == Limits.digestCharacters,
                          source.digest.utf8.allSatisfy(Limits.hex.contains),
                          try source.name.checked("原件名", limit: Policy.maxFileName) == source.name else { throw Limits.invalid }
                    if sourceLabels[source.digest] == nil { sourceLabels[source.digest] = source.name }
                    buckets[.init(kind: .source, identity: source.digest), default: []].append(item.id)
                }
            }
        }
        var groups = [DuplicateKind: [DuplicateGroup]]()
        for (id, keys) in buckets where keys.count >= Limits.minimumMembers {
            try Task.checkCancellation()
            if let other {
                guard keys.first?.library == primary.id, keys.last?.library == other.id else { continue }
            }
            let ordered = keys.sorted { left, right in
                if left.library != right.library { return left.library == primary.id }
                guard let a = entries[left], let b = entries[right] else { return false }
                return LibraryOrder.latest.precedes(a, b)
            }
            guard let first = ordered.first, let entry = entries[first] else { throw Limits.invalid }
            let title = id.kind == .source ? sourceLabels[id.identity] ?? entry.doc.title : entry.doc.title
            groups[id.kind, default: []].append(.init(id: id, title: title, members: ordered))
        }
        for category in DuplicateKind.allCases {
            try Task.checkCancellation()
            groups[category]?.sort {
                if $0.members.count != $1.members.count { return $0.members.count > $1.members.count }
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.id.identity < $1.id.identity : order == .orderedAscending
            }
        }
        self.groups = groups
        self.entries = entries
        self.incoming = incoming
    }

    func resolve(_ key: EntryKey, in current: [Shelf], writing: Bool = false) throws -> Entry {
        guard let expected = snapshots.first(where: { $0.id == key.library }),
              let shelf = current.first(where: { $0.id == key.library }),
              expected == DuplicateSnapshot(shelf), let item = entries[key],
              let doc = shelf.library.documents.first(where: { $0.id == key.document }),
              item.doc == doc, item.doc.body.utf8.elementsEqual(doc.body.utf8) else { throw Limits.changed }
        if writing && (comparingLibraries || !shelf.mode.writable) { throw Problem("跨库对比和只读库不支持修改。") }
        return Entry(library: shelf.library, mode: shelf.mode, doc: doc)
    }
}

struct DuplicateReport: Sendable {
    struct Storage: Sendable {
        var files = 0
        var bytes = 0
        var references = 0
    }
    let index: DuplicateIndex
    let storage: [String: Storage]

    init(_ shelf: Shelf, other: Shelf? = nil) throws {
        let trace = UUID().uuidString
        Desktop.log.info("Duplicate review \(trace, privacy: .public) starting")
        do {
            let index = try DuplicateIndex(shelf, other: other)
            var storage = [String: Storage]()
            for library in ([shelf] + [other].compactMap { $0 }).map(\.library) {
                try Task.checkCancellation()
                // Usage counts each stored path once, including distinct extensions for the same bytes.
                let usage = try LibraryStore.usage(of: library)
                for file in usage.originals {
                    let key = EntryKey(library: library.id, document: file.document)
                    guard let source = index.entries[key]?.doc.sources.first(where: { $0.id == file.id }),
                          file.name == source.name, file.references > 0 else {
                        throw Problem("原件引用与当前知识库不一致，请刷新。")
                    }
                    storage[source.digest, default: .init()].files += 1
                    storage[source.digest, default: .init()].bytes += file.bytes
                    storage[source.digest, default: .init()].references += file.references
                }
            }
            guard (index.groups[.source] ?? []).allSatisfy({ storage[$0.id.identity]?.references == $0.members.count }) else {
                throw Problem("原件复用数量已变化，请刷新。")
            }
            self.index = index
            self.storage = storage
            let count = index.groups.values.reduce(0) { $0 + $1.count }
            Desktop.log.info("Duplicate review \(trace, privacy: .public) found \(count, privacy: .public) groups")
        } catch {
            if !Task.isCancelled { Desktop.log.error("Duplicate review \(trace, privacy: .public) failed") }
            throw error
        }
    }

    func removalTarget(_ candidate: EntryKey, comparedWith baseline: EntryKey,
                       group: DuplicateGroup.ID, in current: [Shelf]) throws -> Entry {
        guard candidate != baseline,
              let selected = index.groups[group.kind]?.first(where: { $0.id == group }),
              selected.members.contains(candidate), selected.members.contains(baseline) else {
            throw Problem("对比对象已变化，请重新选择。")
        }
        _ = try index.resolve(baseline, in: current)
        return try index.resolve(candidate, in: current, writing: true)
    }
}

struct DuplicateComparison: Sendable {
    struct Attachment: Identifiable, Sendable {
        let id: String
        let left: String?
        let right: String?
    }

    let changes: HistoryComparison
    let attachments: [Attachment]
    let sourceOrderChanged: Bool

    init(_ a: Document, _ b: Document) {
        // Importing a shared file twice creates distinct source IDs. Compare the bytes and names here.
        var left = a, right = b
        left.sources = []
        right.sources = []
        changes = HistoryComparison(previous: left, current: right)
        let aNames = Dictionary(a.sources.map { ($0.digest, $0.name) }, uniquingKeysWith: { first, _ in first })
        let bNames = Dictionary(b.sources.map { ($0.digest, $0.name) }, uniquingKeysWith: { first, _ in first })
        let aOrder = a.sources.map(\.digest), bOrder = b.sources.map(\.digest)
        sourceOrderChanged = Set(aOrder) == Set(bOrder) && aOrder != bOrder
        let order = aOrder + bOrder.filter { aNames[$0] == nil }
        attachments = order.map { .init(id: $0, left: aNames[$0], right: bNames[$0]) }
    }
}
