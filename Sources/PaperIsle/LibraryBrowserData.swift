import Foundation
import UniformTypeIdentifiers
import CoreTransferable
import IsleCore

enum LibraryOrder: String, Codable, CaseIterable {
    case latest = "最近更新", oldest = "最早更新", title = "标题顺序", sources = "资料数量", manual = "手动排序"

    func precedes(_ lhs: Entry, _ rhs: Entry) -> Bool {
        let a = lhs.doc, b = rhs.doc
        if self == .manual {
            if a.position != b.position { return (a.position ?? .max) < (b.position ?? .max) }
            // Legacy recoveries can share an explicit rank. Editing either item must not swap them.
            if a.position != nil {
                if lhs.id.library != rhs.id.library { return lhs.id.library.uuidString < rhs.id.library.uuidString }
                return a.id.uuidString < b.id.uuidString
            }
        }
        if self == .sources && a.sources.count != b.sources.count { return a.sources.count > b.sources.count }
        if self != .title && a.modified != b.modified {
            return self == .oldest ? a.modified < b.modified : a.modified > b.modified
        }
        let order = a.title.localizedStandardCompare(b.title)
        if order != .orderedSame { return order == .orderedAscending }
        if lhs.id.library != rhs.id.library { return lhs.id.library.uuidString < rhs.id.library.uuidString }
        return a.id.uuidString < b.id.uuidString
    }
}

enum LibraryKind: String, CaseIterable, Codable, Sendable {
    case all = "全部类型", note = "纯笔记", topic = "带资料", pdf = "含 PDF", untagged = "无标签", root = "未归档"
    case image = "含图片", word = "含 Word", workbook = "含 Excel", slides = "含 PowerPoint"

    func accepts(_ doc: Document) -> Bool {
        switch self {
        case .all: return true
        case .note: return doc.sources.isEmpty
        case .topic: return !doc.sources.isEmpty
        case .pdf: return doc.sources.contains { ($0.name as NSString).pathExtension.lowercased() == Policy.pdfExtension }
        case .image, .word, .workbook, .slides:
            return doc.sources.contains { source in
                switch (self, AttachmentFormat.kind(ext: (source.name as NSString).pathExtension)) {
                case (.image, .image), (.word, .word), (.workbook, .workbook), (.slides, .slides): return true
                default: return false
                }
            }
        case .untagged: return doc.tags.isEmpty
        case .root: return doc.folderID == nil
        }
    }
}

struct LibraryFilter: Codable, Equatable, Sendable {
    var kind = LibraryKind.all
    var tag: String?
    var recursive = true
    func includes(_ doc: Document) -> Bool {
        guard kind.accepts(doc) else { return false }
        guard let tag else { return true }
        let key = Organization.key(tag)
        return doc.tags.contains { Organization.key($0) == key }
    }
    var isRestricted: Bool { tag != nil || kind != .all }
}

struct LibraryTagCount: Identifiable {
    let name: String
    let id: String
    var count: Int
}

struct FolderLine: Identifiable {
    let folder: LibraryFolder
    let level: Int
    let count: Int
    let hasChildren: Bool
    var id: UUID { folder.id }
}

struct LibraryIndex {
    let branches: [UUID?: [LibraryFolder]]
    let byID: [UUID: LibraryFolder]
    let counts: [UUID: Int]
    let directCounts: [UUID: Int]
    let directPositions: [UUID: [Int]]
    private let documentPositions: [UUID: Int]
    private let libraryID: UUID
    private let revision: UUID
    private let root: URL

    func matches(_ library: Library) -> Bool {
        libraryID == library.id && revision == library.revision && root == library.root
    }

    func document(_ id: UUID, in library: Library) -> Document? {
        guard matches(library), let offset = documentPositions[id],
              library.documents.indices.contains(offset), library.documents[offset].id == id else { return nil }
        return library.documents[offset]
    }

    let tags: [LibraryTagCount]
    let sourceCount: Int
    let totals: Int
    init(_ library: Library) {
        libraryID = library.id
        revision = library.revision
        root = library.root
        branches = Dictionary(grouping: library.folders, by: \.parentID).mapValues { children in
            children.sorted {
                let left = $0.profile?.order, right = $1.profile?.order
                if left != right { return (left ?? .max) < (right ?? .max) }
                if left != nil { return $0.id.uuidString < $1.id.uuidString }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        let map = Dictionary(library.folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        byID = map
        var documents = [UUID: Int]()
        var positions = [UUID: [Int]]()
        var tagCounts = [String: LibraryTagCount]()
        var sources = Set<String>()
        for (offset, doc) in library.documents.enumerated() {
            if documents[doc.id] == nil { documents[doc.id] = offset }
            if let folder = doc.folderID { positions[folder, default: []].append(offset) }
            sources.formUnion(doc.sources.map(\.digest))
            for tag in doc.tags {
                let key = Organization.key(tag)
                tagCounts[key, default: LibraryTagCount(name: tag, id: key, count: 0)].count += 1
            }
        }
        documentPositions = documents
        directPositions = positions
        directCounts = positions.mapValues(\.count)
        var tally = directCounts
        // Aggregate children only once. A chain with hundreds of documents stays linear.
        var pending = map.mapValues { _ in 0 }
        for child in map.values {
            if let parent = child.parentID { pending[parent, default: 0] += 1 }
        }
        var leaves = pending.compactMap { $0.value == 0 ? $0.key : nil }
        while let id = leaves.popLast() {
            guard let parent = map[id]?.parentID else { continue }
            if let count = tally[id] { tally[parent, default: 0] += count }
            pending[parent, default: 0] -= 1
            if pending[parent] == 0 { leaves.append(parent) }
        }
        counts = tally
        totals = library.documents.count
        sourceCount = sources.count
        tags = Self.combineTags([Array(tagCounts.values)])
    }

    static func combineTags(_ groups: [[LibraryTagCount]]) -> [LibraryTagCount] {
        var total = [String: LibraryTagCount]()
        for tag in groups.joined() {
            total[tag.id, default: .init(name: tag.name, id: tag.id, count: 0)].count += tag.count
        }
        return total.values.sorted {
            $0.count == $1.count ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.count > $1.count
        }
    }

    func path(to id: UUID?) -> [LibraryFolder] {
        var result = [LibraryFolder]()
        var next = id
        var seen = Set<UUID>()
        while let key = next, seen.insert(key).inserted, let folder = byID[key] {
            result.append(folder)
            next = folder.parentID
        }
        return result.reversed()
    }

    func compactPath(to id: UUID?, limit: Int = BrowserLayout.previewDepth) -> String {
        var names = [String]()
        var next = id
        while let key = next, let folder = byID[key], names.count < limit {
            names.append(folder.name)
            next = folder.parentID
        }
        if next != nil { names.append("…") }
        return names.reversed().joined(separator: " / ")
    }

    func visible(in library: UUID, expanded: Set<Scope>) -> [FolderLine] {
        guard expanded.contains(.library(library)) else { return [] }
        var lines = [FolderLine]()
        var stack = (branches[nil] ?? []).reversed().map { ($0, 1) }
        var seen = Set<UUID>()
        while let (folder, level) = stack.popLast() {
            guard seen.insert(folder.id).inserted else { continue }
            let children = branches[folder.id] ?? []
            lines.append(.init(folder: folder, level: level, count: counts[folder.id] ?? 0, hasChildren: !children.isEmpty))
            if expanded.contains(.folder(library, folder.id)) {
                stack.append(contentsOf: children.reversed().map { ($0, level + 1) })
            }
        }
        return lines
    }
}

/// This payload only travels between views in this process. All IDs are checked again on drop.
struct DocumentTransfer: Codable, Transferable {
    static let type = UTType(exportedAs: "local.paperisle.mac.library-documents")
    let libraryID: UUID
    let revision: UUID
    let ids: Set<UUID>
    var folderID: UUID? = nil
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type).visibility(.ownProcess)
    }

    func change(in shelf: Shelf, folder: UUID?) throws -> LibraryChange {
        guard libraryID == shelf.id else { throw Problem("移动仅限同一知识库。跨库整理可使用“分享选集”。") }
        if let folderID {
            guard ids.isEmpty, shelf.mode.writable, revision == shelf.library.revision else {
                throw Problem("知识库已更新或为只读，不能移动目录。")
            }
            return try OrganizationAction.moveFolder(folderID).change(in: shelf.library, text: "", destination: folder)
        }
        guard shelf.mode.writable, revision == shelf.library.revision, !ids.isEmpty,
              ids.count <= Policy.maxTopics, ids.isSubset(of: Set(shelf.library.documents.map(\.id))),
              folder == nil || shelf.library.folders.contains(where: { $0.id == folder }) else {
            throw Problem("目标只读或内容已更新，未移动文档。")
        }
        return .moveDocuments(ids, folder)
    }
}
