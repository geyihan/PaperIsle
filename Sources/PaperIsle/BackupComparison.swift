import Foundation
import CryptoKit
import OSLog
import IsleCore

/// Read-only comparison of two already loaded snapshots. All identities are
/// scoped to one library. File integrity is verified by the archive reader.
struct BackupComparison: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case document = "文档", folder = "文件夹"
    }

    enum Status: String, CaseIterable, Sendable {
        case changed = "有变化", backupOnly = "仅备份", currentOnly = "仅当前", same = "相同"
    }

    enum Field: String, Sendable {
        case title = "名称", body = "正文", sources = "原件", tags = "标签", links = "双链"
        case attributes = "属性", parent = "所在目录", order = "排序", profile = "文件夹首页", date = "修改时间"
    }

    struct Row: Identifiable, Sendable {
        let id: UUID
        let fields: [Field]
    }

    private enum Limits {
        static let invalid = Problem("文档或目录信息无效，无法比较备份。")
        static let wrongLibrary = Problem("当前库与备份的知识库标识不同，无法比较。")
        static let identifierBytes = UUID().uuidString.utf8.count
        static let maxFolders = Policy.maxManifest / identifierBytes
        static let digestCharacters = SHA256.byteCount * 2
        static let hex = Set("0123456789abcdef".utf8)
        static let hiddenPrefix = "."
        static let pathSeparators = CharacterSet(charactersIn: "/\\")
        static let root = "根目录"
        static let separator = " / "
        static let shortened = "…"
    }

    struct Snapshot: Sendable {
        let name: String
        let documents: [UUID: Document]
        let folders: [UUID: LibraryFolder]

        private struct Child: Hashable {
            let parent: UUID?
            let name: String
        }

        fileprivate init(_ library: Library) throws {
            guard library.documents.count <= Policy.maxTopics, library.folders.count <= Limits.maxFolders,
                  Self.valid(library.name, limit: Policy.maxName) else { throw Limits.invalid }
            name = library.name
            var folders = [UUID: LibraryFolder]()
            var documents = [UUID: Document]()
            var identifiers = Set<UUID>()
            var siblings = Set<Child>()
            var remaining = Policy.maxManifest
            for folder in library.folders {
                try Task.checkCancellation()
                guard identifiers.insert(folder.id).inserted,
                      try Organization.folderName(folder.name) == folder.name,
                      siblings.insert(Child(parent: folder.parentID, name: Organization.key(folder.name))).inserted
                else { throw Limits.invalid }
                let parentBytes = folder.parentID == nil ? .zero : Limits.identifierBytes
                remaining -= Limits.identifierBytes + parentBytes + folder.name.utf8.count
                guard remaining >= .zero else { throw Limits.invalid }
                if let profile = folder.profile {
                    guard profile.order.map({ (0...Policy.maxRecord).contains($0) }) ?? true,
                          profile.summary.isEmpty || Self.valid(profile.summary, limit: Policy.maxFolderSummary),
                          profile.owner.isEmpty || Self.valid(profile.owner, limit: Policy.maxName)
                    else { throw Limits.invalid }
                }
                folders[folder.id] = folder
            }
            // Visit each chain once. A second visit within the same walk is a cycle.
            var visited = [UUID: UUID]()
            for start in folders.keys where visited[start] == nil {
                var next: UUID? = start
                while let id = next {
                    try Task.checkCancellation()
                    if let owner = visited[id] {
                        guard owner != start else { throw Limits.invalid }
                        break
                    }
                    guard let folder = folders[id] else { throw Limits.invalid }
                    visited[id] = start
                    next = folder.parentID
                }
            }

            for doc in library.documents {
                try Task.checkCancellation()
                guard identifiers.insert(doc.id).inserted, Self.valid(doc.title, limit: Policy.maxName),
                      doc.modified >= .distantPast, doc.modified <= .distantFuture,
                      doc.folderID.map({ folders[$0] != nil }) ?? true,
                      doc.position.map({ (0..<Policy.maxTopics).contains($0) }) ?? true,
                      doc.sources.count <= Policy.maxFiles, doc.references.count <= Policy.maxReferences,
                      !doc.references.values.contains(doc.id),
                      doc.references.keys.allSatisfy({ Self.valid($0, limit: Policy.maxName) }),
                      doc.tags.count <= Policy.maxTags, doc.tags.allSatisfy({ Self.valid($0, limit: Policy.maxTagName) }),
                      try Organization.tags(doc.tags) == doc.tags else { throw Limits.invalid }
                try Details.validateAttributes(doc.attributes)
                try MarkdownPolicy.validate(doc.body)
                guard !doc.sources.isEmpty || !doc.body.clean.isEmpty else { throw Limits.invalid }
                var digests = Set<String>()
                for source in doc.sources {
                    guard identifiers.insert(source.id).inserted, Self.valid(source.name, limit: Policy.maxFileName),
                          !source.name.hasPrefix(Limits.hiddenPrefix),
                          source.name.rangeOfCharacter(from: Limits.pathSeparators) == nil,
                          Policy.extensions.contains((source.name as NSString).pathExtension.lowercased()),
                          source.digest.utf8.count == Limits.digestCharacters,
                          source.digest.utf8.allSatisfy(Limits.hex.contains),
                          digests.insert(source.digest).inserted else { throw Limits.invalid }
                }
                documents[doc.id] = doc
            }
            self.documents = documents
            self.folders = folders
        }

        private static func valid(_ text: String, limit: Int) -> Bool {
            text.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size &&
                (try? text.checked("名称", limit: limit)) == text
        }

        /// Build only the tail of a visible path. A long chain of empty
        /// folders must not generate a quadratic set of breadcrumb strings.
        func location(_ parent: UUID?) -> String {
            var parts = [String]()
            var next = parent
            while let id = next, parts.count < BrowserLayout.previewDepth, let folder = folders[id] {
                parts.append(folder.name)
                next = folder.parentID
            }
            if next != nil { parts.append(Limits.shortened) }
            return parts.isEmpty ? Limits.root : parts.reversed().joined(separator: Limits.separator)
        }
    }

    let id = UUID()
    let backup: Snapshot
    let current: Snapshot
    private let groups: [Kind: [Status: [Row]]]

    var renamed: Bool { !Self.exact(backup.name, current.name) }
    var changedDocuments: Int { rows(.document, .changed).count }
    var changedFolders: Int { rows(.folder, .changed).count }
    var onlyInBackup: Int { rows(.document, .backupOnly).count }
    var onlyInCurrent: Int { rows(.document, .currentOnly).count }
    var onlyFoldersInBackup: Int { rows(.folder, .backupOnly).count }
    var onlyFoldersInCurrent: Int { rows(.folder, .currentOnly).count }
    var unchangedDocuments: Int { rows(.document, .same).count }
    var unchangedFolders: Int { rows(.folder, .same).count }
    var documentChanges: Int { changedDocuments + onlyInBackup + onlyInCurrent }
    var folderChanges: Int { changedFolders + onlyFoldersInBackup + onlyFoldersInCurrent }
    var identical: Bool { !renamed && documentChanges == .zero && folderChanges == .zero }

    func rows(_ kind: Kind, _ status: Status) -> [Row] { groups[kind]?[status] ?? [] }

    func initialStatus(for kind: Kind) -> Status {
        Status.allCases.first { !rows(kind, $0).isEmpty } ?? .same
    }

    /// Only compute an excerpt for an expanded row. Unlike a whole-body line
    /// diff, this bounds both memory and the amount of text given to SwiftUI.
    func bodyExcerpt(for row: Row, in snapshot: Snapshot) -> String? {
        guard row.fields.contains(.body), let original = backup.documents[row.id]?.body,
              let live = current.documents[row.id]?.body, let text = snapshot.documents[row.id]?.body
        else { return nil }
        let scalars = text.unicodeScalars
        var first = scalars.startIndex
        for (a, b) in zip(original.unicodeScalars, live.unicodeScalars) {
            guard a == b, first < scalars.endIndex else { break }
            scalars.formIndex(after: &first)
        }
        let start = scalars.index(first, offsetBy: -Desktop.contextLength, limitedBy: scalars.startIndex) ?? scalars.startIndex
        let end = scalars.index(first, offsetBy: Policy.excerptLength, limitedBy: scalars.endIndex) ?? scalars.endIndex
        return (start == scalars.startIndex ? "" : Limits.shortened) + String(scalars[start..<end]) +
            (end == scalars.endIndex ? "" : Limits.shortened)
    }

    init(backup: Library, current: Library) throws {
        try Task.checkCancellation()
        guard backup.id == current.id else { throw Limits.wrongLibrary }
        let trace = id.uuidString
        Desktop.log.info("Backup comparison started \(trace, privacy: .public)")
        do {
            self.backup = try Snapshot(backup)
            self.current = try Snapshot(current)
            groups = [
                .document: try Self.compare(backup.documents, current.documents, self.backup.documents,
                                            self.current.documents, changes: Self.changes),
                .folder: try Self.compare(backup.folders, current.folders, self.backup.folders,
                                          self.current.folders, changes: Self.changes)
            ]
            try Task.checkCancellation()
            let documents = documentChanges, folders = folderChanges
            Desktop.log.info("Backup comparison completed \(trace, privacy: .public), documents \(documents), folders \(folders)")
        } catch {
            Desktop.log.error("Backup comparison interrupted \(trace, privacy: .public)")
            throw error
        }
    }

    private static func compare<Item: Identifiable>(_ prior: [Item], _ live: [Item],
        _ before: [UUID: Item], _ after: [UUID: Item], changes: (Item, Item) -> [Field]
    ) throws -> [Status: [Row]] where Item.ID == UUID {
        var result = [Status: [Row]]()
        for item in prior {
            try Task.checkCancellation()
            if let next = after[item.id] {
                let fields = changes(item, next)
                result[fields.isEmpty ? .same : .changed, default: []].append(Row(id: item.id, fields: fields))
            } else {
                result[.backupOnly, default: []].append(Row(id: item.id, fields: []))
            }
        }
        for item in live {
            try Task.checkCancellation()
            if before[item.id] == nil { result[.currentOnly, default: []].append(Row(id: item.id, fields: [])) }
        }
        return result
    }

    private static func exact(_ before: String, _ after: String) -> Bool {
        before.utf8.elementsEqual(after.utf8)
    }

    private static func matching<Value>(_ old: [String: Value], _ new: [String: Value],
                                        by match: (Value, Value) -> Bool) -> Bool {
        old.count == new.count && old.allSatisfy { key, value in
            guard let index = new.index(forKey: key) else { return false }
            return exact(key, new[index].key) && match(value, new[index].value)
        }
    }

    private static func changes(_ old: Document, _ new: Document) -> [Field] {
        var result = [Field]()
        if !exact(old.title, new.title) { result.append(.title) }
        if !exact(old.body, new.body) { result.append(.body) }
        // Source segments are regenerated on load. Restoration copies original
        // file bytes and references, not a transient text extraction result.
        if !old.sources.elementsEqual(new.sources, by: {
            $0.id == $1.id && exact($0.name, $1.name) && $0.digest == $1.digest
        }) { result.append(.sources) }
        if !old.tags.elementsEqual(new.tags, by: exact) { result.append(.tags) }
        if !matching(old.attributes, new.attributes, by: exact) { result.append(.attributes) }
        if !matching(old.references, new.references, by: ==) { result.append(.links) }
        if old.folderID != new.folderID { result.append(.parent) }
        if old.position != new.position { result.append(.order) }
        if old.modified != new.modified { result.append(.date) }
        return result
    }

    private static func changes(_ old: LibraryFolder, _ new: LibraryFolder) -> [Field] {
        var result = [Field]()
        if !exact(old.name, new.name) { result.append(.title) }
        if old.parentID != new.parentID { result.append(.parent) }
        if old.profile?.order != new.profile?.order { result.append(.order) }
        let before = old.profile ?? FolderProfile(), after = new.profile ?? FolderProfile()
        if before.icon != after.icon || before.color != after.color ||
            !exact(before.summary, after.summary) || !exact(before.owner, after.owner) {
            result.append(.profile)
        }
        return result
    }
}
