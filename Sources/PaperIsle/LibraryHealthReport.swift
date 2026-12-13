import Foundation
import IsleCore

enum LibraryHealthGroup: CaseIterable, Sendable {
    case brokenLinks, ambiguousLinks, unboundLinks, isolated, unfiled, untagged, stale, noText, emptyFolders

    var title: String {
        switch self {
        case .brokenLinks: return "目标失效"
        case .ambiguousLinks: return "同名链接"
        case .unboundLinks: return "未绑定链接"
        case .isolated: return "孤立文档"
        case .unfiled: return "未归档"
        case .untagged: return "无标签"
        case .stale: return ModificationWindow.stale.rawValue
        case .noText: return "原件无文字"
        case .emptyFolders: return "空文件夹"
        }
    }

    var explanation: String {
        switch self {
        case .brokenLinks: return "原目标已移除或未随库分享。可以恢复原目标，或为正文中的链接指定同库文档。"
        case .ambiguousLinks: return "本库有多篇同名文档。可按目录指定链接目标，保留原来的文字。"
        case .unboundLinks: return "正文链接尚未绑定。可指定同库目标，或者在目标唯一时重新保存原文。"
        case .isolated: return "没有有效的库内引用。可从另一篇文档建立引用，也可保留为独立笔记。"
        case .unfiled: return "文档直接保存在库根目录。"
        case .untagged: return "没有设置标签的文档，包含已归档的文档。"
        case .stale: return "按修改时间从早到晚排列。阅读或整理标签不会改变修改时间。"
        case .noText: return "至少一个原件没有内嵌文字。图片或扫描件可在本机识别，识别结果不改变此项。"
        case .emptyFolders: return "没有文档或子文件夹的目录。空目录也可保留作为项目结构。"
        }
    }

    var symbol: String {
        switch self {
        case .brokenLinks: return "exclamationmark.triangle"
        case .ambiguousLinks: return "questionmark.diamond"
        case .unboundLinks: return "link"
        case .isolated: return "circle.dotted"
        case .unfiled: return "tray"
        case .untagged: return "tag"
        case .stale: return "clock"
        case .noText: return "paperclip"
        case .emptyFolders: return "folder"
        }
    }

    var countUnit: String { self == .emptyFolders ? "个" : "篇" }
}

/// A read-only report of a single validated, mounted library snapshot. No files are opened here.
struct LibraryHealthReport: Sendable {
    struct Row: Identifiable, Sendable {
        let id: UUID
        let title: String
        let parent: UUID?
        var detail = ""
        // Keep the exact label independent of delimiters, truncation and localized display text.
        var repairLabel: String?
    }

    private static let previewLimit = 3
    private static let invalid = Problem("文档标识、目录结构或检查数据无效，请刷新知识库。")
    private static let changed = Problem("知识库内容或权限已变化，请重新检查。")
    private(set) var rows = [LibraryHealthGroup: [Row]]()
    private(set) var documents = [UUID: Document]()
    private(set) var folders = [UUID: LibraryFolder]()
    private(set) var affectedCount = 0
    let shelf: Shelf
    let date: Date

    var initialGroup: LibraryHealthGroup {
        LibraryHealthGroup.allCases.first { rows[$0]?.isEmpty == false } ?? .unfiled
    }

    init(_ shelf: Shelf, now: Date = Date()) throws {
        self.shelf = shelf
        date = now
        let library = shelf.library
        guard library.documents.count <= Policy.maxTopics, now.timeIntervalSinceReferenceDate.isFinite,
              library.folders.count <= Policy.maxManifest / UUID().uuidString.utf8.count else { throw Self.invalid }
        try Task.checkCancellation()
        var occupied = Set<UUID>()
        var identifiers = Set<UUID>()
        for folder in library.folders {
            try Task.checkCancellation()
            guard identifiers.insert(folder.id).inserted, try Organization.folderName(folder.name) == folder.name else {
                throw Self.invalid
            }
            folders[folder.id] = folder
            if let parent = folder.parentID { occupied.insert(parent) }
        }
        try validatePaths()

        var titleCounts = [String: Int]()
        for doc in library.documents {
            try Task.checkCancellation()
            guard identifiers.insert(doc.id).inserted, doc.body.utf8.count <= Policy.maxRecord,
                  doc.title.utf8.count <= Policy.maxName * MemoryLayout<Unicode.Scalar>.size,
                  try doc.title.checked("文档名称", limit: Policy.maxName) == doc.title,
                  doc.body.count <= Policy.maxNote, doc.sources.count <= Policy.maxFiles,
                  doc.modified >= .distantPast, doc.modified <= .distantFuture,
                  doc.references.count <= Policy.maxReferences, !doc.references.values.contains(doc.id),
                  try Organization.tags(doc.tags) == doc.tags else { throw Self.invalid }
            for source in doc.sources {
                guard identifiers.insert(source.id).inserted, source.segments.count <= Policy.maxSegments,
                      source.name.utf8.count <= Policy.maxFileName * MemoryLayout<Unicode.Scalar>.size,
                      try source.name.checked("原件名称", limit: Policy.maxFileName) == source.name else { throw Self.invalid }
            }
            if let folder = doc.folderID {
                guard folders[folder] != nil else { throw Self.invalid }
                occupied.insert(folder)
            }
            documents[doc.id] = doc
            titleCounts[Organization.key(doc.title), default: 0] += 1
        }

        var connected = Set<UUID>()
        for doc in library.documents {
            try Task.checkCancellation()
            if doc.folderID == nil { add(doc, to: .unfiled) }
            if doc.tags.isEmpty { add(doc, to: .untagged) }
            if ModificationWindow.stale.includes(doc.modified, now: now) { add(doc, to: .stale) }
            let empty = doc.sources.filter { $0.segments.isEmpty }.map(\.name)
            if !empty.isEmpty { add(doc, to: .noText, detail: Self.preview(empty)) }
            guard !doc.references.isEmpty || doc.body.contains(DocumentAddition.opening) else { continue }
            var links = [LibraryHealthGroup: [String]]()
            // A stored ID takes precedence even when the target changed title or a new document reused it.
            for (label, target) in doc.references {
                guard label.utf8.count <= Policy.maxName * MemoryLayout<Unicode.Scalar>.size,
                      try label.checked("链接标题", limit: Policy.maxName) == label else { throw Self.invalid }
                if documents[target] == nil { links[.brokenLinks, default: []].append(label) }
                else { connected.insert(doc.id); connected.insert(target) }
            }
            let ownTitle = Organization.key(doc.title)
            let occurrences = try WikiLinks.counts(in: doc.body)
            for label in occurrences.keys where doc.references[label] == nil {
                let title = Organization.key(label)
                let count = titleCounts[title, default: 0] - (title == ownTitle ? 1 : 0)
                let group: LibraryHealthGroup = count > 1 ? .ambiguousLinks : .unboundLinks
                links[group, default: []].append(label)
            }
            for (group, labels) in links {
                let sorted = labels.sorted()
                let visible = sorted.first { occurrences[$0] != nil }
                add(doc, to: group, detail: Self.preview(sorted), repairLabel: visible)
            }
        }
        for doc in library.documents where !connected.contains(doc.id) { add(doc, to: .isolated) }
        for folder in library.folders where !occupied.contains(folder.id) {
            rows[.emptyFolders, default: []].append(Row(id: folder.id, title: folder.name, parent: folder.parentID))
        }
        let byID = documents
        rows[.stale]?.sort {
            (byID[$0.id]?.modified ?? .distantPast) < (byID[$1.id]?.modified ?? .distantPast)
        }
        var affected = Set<UUID>()
        for (group, items) in rows where group != .emptyFolders { affected.formUnion(items.map(\.id)) }
        affectedCount = affected.count
        try Task.checkCancellation()
    }

    // Each ancestor chain is checked once, with no recursion or precomputed full paths.
    private func validatePaths() throws {
        var seen = [UUID: UUID]()
        for id in folders.keys where seen[id] == nil {
            var next: UUID? = id
            while let node = next {
                try Task.checkCancellation()
                if let start = seen[node] {
                    guard start != id else { throw Self.invalid }
                    break
                }
                guard let folder = folders[node] else { throw Self.invalid }
                seen[node] = id
                next = folder.parentID
            }
        }
    }

    private mutating func add(_ doc: Document, to group: LibraryHealthGroup, detail: String = "",
                              repairLabel: String? = nil) {
        rows[group, default: []].append(Row(id: doc.id, title: doc.title, parent: doc.folderID,
                                           detail: detail, repairLabel: repairLabel))
    }

    private static func preview(_ values: [String]) -> String {
        let names = values.prefix(previewLimit).joined(separator: "、")
        return values.count > previewLimit ? "\(names) 等 \(values.count) 项" : names
    }

    func filteredRows(_ group: LibraryHealthGroup, query: String) throws -> [Row] {
        guard query.utf8.count <= ReadingPolicy.maxQueryBytes, query.count <= Policy.maxQuery,
              query.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("搜索内容含控制字符或超过 \(Policy.maxQuery) 个字符。")
        }
        let source = rows[group] ?? []
        let term = query.clean
        if term.isEmpty { return source }
        return try source.filter { item in
            try Task.checkCancellation()
            return item.title.localizedCaseInsensitiveContains(term)
        }
    }

    func matches(_ current: Shelf?) -> Bool {
        guard let current else { return false }
        return current.id == shelf.id && current.mode == shelf.mode && current.library.root == shelf.library.root &&
            current.library.revision == shelf.library.revision && current.library.documents == shelf.library.documents &&
            current.library.folders == shelf.library.folders
    }

    /// Require a non-empty subset of the visible category before carrying any IDs into a batch action.
    func validate(_ ids: Set<UUID>, group: LibraryHealthGroup, in current: Shelf?, writing: Bool = false) throws {
        guard matches(current), let current, !writing || current.mode.writable else {
            throw Self.changed
        }
        guard !ids.isEmpty, let items = rows[group], ids.count <= items.count,
              ids.isSubset(of: items.lazy.map(\.id)) else { throw Problem("所选项目不在本次检查结果中。") }
    }
}
