import Foundation

/// IDs and tags remain metadata. WikiLayout validates folder names separately before materializing them.
package enum Organization {
    private static let reserved: Set<String> = [".", ".."]
    private static let folderSeparators = CharacterSet(charactersIn: "/\\:")
    private static let tagSeparators = CharacterSet(charactersIn: "#,，")
    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let maxBytesPerCharacter = MemoryLayout<Unicode.Scalar>.size

    package static func key(_ name: String) -> String {
        name.clean.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: locale)
    }

    package static func folderName(_ input: String) throws -> String {
        guard input.utf8.count <= Policy.maxRecord else { throw manifestTooLarge }
        let value = try input.checked("文件夹名称", limit: Policy.maxFolderName)
        guard value.utf8.count <= Policy.maxFolderName * maxBytesPerCharacter,
              !reserved.contains(value), value.rangeOfCharacter(from: folderSeparators) == nil else {
            throw Problem("文件夹名称过长或含有路径分隔符、冒号、单点或双点。")
        }
        return value
    }

    package static func tags(_ input: [String]) throws -> [String] {
        guard input.count <= Policy.maxTags else { throw tagLimit }
        var result: [String] = []
        var seen = Set<String>()
        for tag in input {
            let value = try tag.checked("标签", limit: Policy.maxTagName)
            guard value.utf8.count <= Policy.maxTagName * maxBytesPerCharacter,
                  value.rangeOfCharacter(from: tagSeparators) == nil else {
                throw Problem("单个标签过长或含有井号、逗号。")
            }
            if seen.insert(key(value)).inserted { result.append(value) }
        }
        return result
    }

    static let tagLimit = Problem("每篇文档最多设置 \(Policy.maxTags) 个标签。")
    static let missing = Problem("找不到目标文件夹，请刷新知识库。")
    static let cycle = Problem("文件夹路径存在循环，不能移动到自身或下级目录。")
    static let manifestTooLarge = Problem("知识库清单超过 \(Policy.maxManifest / Policy.mebibyte) MiB，无法保存更多目录或文档。")

    /// Resolve import previews using the same name folding and new branches as the writer.
    /// Newly created IDs are local to this calculation and must never be persisted by the UI.
    package static func importDestinations(_ paths: [[String]], below parent: UUID?,
                                           in folders: [LibraryFolder]) throws -> (targets: [UUID?], folders: [LibraryFolder]) {
        guard paths.count <= Policy.maxBatchFiles else { throw importLimit }
        var tree = try Tree(folders)
        try tree.require(parent)
        let targets = try paths.map { try tree.resolve($0, below: parent) }
        return (targets, tree.folders)
    }

    static let importLimit = Problem("一次可导入 1 至 \(Policy.maxBatchFiles) 份资料。")

    struct Tree {
        private struct Child: Hashable {
            let parent: UUID?
            let name: String
        }
        private(set) var folders: [LibraryFolder]
        private(set) var byID: [UUID: LibraryFolder] = [:]
        private var children: [Child: UUID] = [:]
        private static let identifierBytes = UUID().uuidString.utf8.count
        private var minimumBytes = 0

        init(_ rows: [LibraryFolder]) throws {
            folders = rows
            for row in rows {
                guard try folderName(row.name) == row.name, byID[row.id] == nil else { throw LibraryFormat.invalid }
                try row.profile?.validate()
                let index = Child(parent: row.parentID, name: key(row.name))
                guard children[index] == nil else { throw Problem("同一目录下已有这个名称的文件夹。") }
                try register(row, at: index)
            }
            // Each parent chain ends at the root or a previously verified chain.
            // Revisiting the same walk means a cycle, regardless of input order.
            var visitedBy = [UUID: UUID]()
            for row in rows where visitedBy[row.id] == nil {
                var current: UUID? = row.id
                while let id = current {
                    if let origin = visitedBy[id] {
                        guard origin != row.id else { throw cycle }
                        break
                    }
                    guard let node = byID[id] else { throw missing }
                    visitedBy[id] = row.id
                    current = node.parentID
                }
            }
        }

        // The final encoded manifest also accounts for escaping, JSON syntax
        // and document metadata. Reject impossible imports before staging files.
        private mutating func register(_ row: LibraryFolder, at index: Child) throws {
            let parentBytes = row.parentID == nil ? 0 : Self.identifierBytes
            let required = Self.identifierBytes + parentBytes + row.name.utf8.count
            guard required <= Policy.maxManifest - minimumBytes else { throw manifestTooLarge }
            minimumBytes += required
            children[index] = row.id
            byID[row.id] = row
        }

        func require(_ id: UUID?) throws {
            if let id, byID[id] == nil { throw missing }
        }

        func ancestors(for pages: [LibraryFormat.Page]) throws -> [LibraryFolder] {
            var selected = Set<UUID>()
            for page in pages {
                var current = page.folderID
                while let id = current, selected.insert(id).inserted {
                    guard let row = byID[id] else { throw missing }
                    current = row.parentID
                }
            }
            return folders.filter { selected.contains($0.id) }
        }

        mutating func resolve(_ names: [String], below id: UUID?) throws -> UUID? {
            try require(id)
            guard names.count <= Policy.maxManifest / Self.identifierBytes else { throw manifestTooLarge }
            var parent = id
            for name in names {
                try Task.checkCancellation()
                let checked = try folderName(name)
                let index = Child(parent: parent, name: key(checked))
                if let existing = children[index] {
                    parent = existing
                } else {
                    let row = LibraryFolder(name: checked, parentID: parent)
                    try register(row, at: index)
                    folders.append(row)
                    parent = row.id
                }
            }
            return parent
        }
    }
}

extension LibraryFormat.Manifest {
    var hierarchy: [LibraryFolder] { folders ?? [] }

    var hasModernAttachments: Bool {
        documents.contains { $0.sources.contains { AttachmentFormat.requiresNewReader(ext: $0.ext) } }
    }

    var hasImageOnlyPDF: Bool {
        documents.contains { $0.sources.contains { $0.imageOnlyPDF == true } }
    }

    /// Once a library has carried organization data, never silently downgrade its format.
    mutating func prepareForWrite() {
        if hierarchical {
            if folders == nil { folders = [] }
            if let wikiSlots {
                let keys = Set(documents.map { $0.id.uuidString })
                let kept = wikiSlots.filter { keys.contains($0.key) }
                self.wikiSlots = kept.isEmpty ? nil : kept
            }
        } else if schema == Policy.scanSchema || hasImageOnlyPDF {
            schema = Policy.scanSchema
            if folders == nil { folders = [] }
        } else if schema == Policy.attachmentSchema || hasModernAttachments {
            schema = Policy.attachmentSchema
            if folders == nil { folders = [] }
        } else if schema == Policy.enrichedSchema || hasDetails {
            schema = Policy.enrichedSchema
            if folders == nil { folders = [] }
        } else if folders != nil || documents.contains(where: { $0.folderID != nil || $0.tags != nil }) {
            schema = Policy.organizationSchema
            if folders == nil { folders = [] }
        }
    }

    func subset(_ selected: [LibraryFormat.Page], libraryID: UUID) throws -> Self {
        let tree = try Organization.Tree(hierarchy)
        let included = try tree.ancestors(for: selected)
        var copy = Self(id: libraryID, name: name, revision: UUID(), documents: selected)
        if !included.isEmpty { copy.folders = included }
        copy.prepareForWrite()
        try copy.validate()
        return copy
    }

    mutating func apply(_ change: LibraryChange) throws {
        var rows = hierarchy
        func index(_ id: UUID) throws -> Int {
            guard let i = rows.firstIndex(where: { $0.id == id }) else { throw Organization.missing }
            return i
        }
        func selection(_ ids: Set<UUID>) throws -> [Int] {
            guard !ids.isEmpty, ids.count <= Policy.maxTopics else { throw LibraryFormat.invalid }
            let indices = documents.indices.filter { ids.contains(documents[$0].id) }
            guard indices.count == ids.count else { throw LibraryFormat.changed }
            return indices
        }
        switch change {
        case let .editFolder(id, profile):
            let i = try index(id)
            var updated = profile
            updated.order = rows[i].profile?.order
            try updated.validate()
            rows[i].profile = updated == FolderProfile() ? nil : updated
        case let .orderFolders(parent, ids):
            let ranks = try Details.ranks(ids, expected: rows.filter { $0.parentID == parent }.map(\.id))
            for i in rows.indices where rows[i].parentID == parent {
                var profile = rows[i].profile ?? FolderProfile()
                profile.order = ranks[rows[i].id]
                rows[i].profile = profile
            }
        case let .orderDocuments(parent, ids):
            let ranks = try Details.ranks(ids, expected: documents.filter { $0.folderID == parent }.map(\.id))
            for i in documents.indices where documents[i].folderID == parent {
                documents[i].position = ranks[documents[i].id]
            }
        case var .create(row):
            row.name = try Organization.folderName(row.name)
            rows.append(row)
        case let .rename(id, raw):
            let i = try index(id)
            rows[i].name = try Organization.folderName(raw)
        case let .moveFolder(id, parent):
            let i = try index(id)
            if rows[i].parentID != parent { rows[i].profile?.order = nil }
            rows[i].parentID = parent
        case let .removeEmpty(id):
            let i = try index(id)
            guard !rows.contains(where: { $0.parentID == id }), !documents.contains(where: { $0.folderID == id }) else {
                throw Problem("文件夹仍有子目录或文档，只能移除空文件夹。")
            }
            rows.remove(at: i)
        case let .moveDocuments(ids, parent):
            if let parent { _ = try index(parent) }
            for i in try selection(ids) where documents[i].folderID != parent {
                documents[i].folderID = parent
                documents[i].position = nil
            }
        case .renameTag, .deleteTag:
            let plan = try TagPlan(change, rows: documents.map { ($0.id, $0.tags ?? []) })
            for index in documents.indices {
                guard let tags = plan.updates[documents[index].id] else { continue }
                documents[index].tags = tags.isEmpty ? nil : tags
            }
        case let .addTags(ids, values), let .removeTags(ids, values):
            let labels = try Organization.tags(values)
            guard !labels.isEmpty else { throw Problem("请选择至少一个有效标签。") }
            let keys = Set(labels.map(Organization.key))
            for i in try selection(ids) {
                var existing = documents[i].tags ?? []
                if case .addTags = change {
                    let previous = Set(existing.map(Organization.key))
                    existing += labels.filter { !previous.contains(Organization.key($0)) }
                    guard existing.count <= Policy.maxTags else { throw Organization.tagLimit }
                } else {
                    existing.removeAll { keys.contains(Organization.key($0)) }
                }
                documents[i].tags = existing.isEmpty ? nil : existing
            }
        case let .renameLibrary(value):
            try LibraryFormat.validateName(value.clean)
            name = value.clean
        }
        if rows != hierarchy { folders = rows }
    }
}
