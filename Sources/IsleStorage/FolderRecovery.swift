import Foundation
import IsleCore

/// Only present in a private folder backup. The stored tree itself is self-contained.
struct FolderRecovery: Codable {
    let rootID: UUID
    let parentID: UUID?
    let nextSiblingID: UUID?
}

package struct RecoveryInfo: Sendable {
    package let libraryID: UUID
    package let itemID: UUID
    package let title: String
    package let isFolder: Bool
    package let folderCount: Int
    package let documentCount: Int
    package let parentID: UUID?
}

extension LibraryFormat.Manifest {
    /// Tree validation has already checked parent references, IDs and cycles.
    /// One root therefore implies that every folder belongs to the same subtree.
    func validateFolderRecovery() throws {
        guard let recovery = folderRecovery else { return }
        let roots = hierarchy.filter { $0.parentID == nil }
        guard schema >= Policy.enrichedSchema, roots.count == 1, roots.first?.id == recovery.rootID,
              documents.allSatisfy({ $0.folderID != nil }),
              !hierarchy.contains(where: { $0.id == recovery.parentID || $0.id == recovery.nextSiblingID }),
              recovery.parentID == nil || recovery.parentID != recovery.nextSiblingID else {
            throw LibraryFormat.invalid
        }
    }

    func recoveryInfo() throws -> RecoveryInfo {
        if let recovery = folderRecovery, let root = hierarchy.first(where: { $0.id == recovery.rootID }) {
            return RecoveryInfo(libraryID: id, itemID: root.id, title: root.name, isFolder: true,
                                folderCount: hierarchy.count, documentCount: documents.count, parentID: recovery.parentID)
        }
        guard folderRecovery == nil, documents.count == 1, let page = documents.first else {
            throw LibraryFormat.invalid
        }
        return RecoveryInfo(libraryID: id, itemID: page.id, title: page.title, isFolder: false,
                            folderCount: 0, documentCount: documents.count, parentID: page.folderID)
    }

    /// A complete subtree includes empty descendants. Preserve existing sibling
    /// order and a reference to the next sibling, even when parents follow children.
    mutating func detachFolder(_ rootID: UUID) throws -> Self {
        let rows = hierarchy
        guard folderRecovery == nil, let index = rows.firstIndex(where: { $0.id == rootID }) else {
            throw Organization.missing
        }
        let parent = rows[index].parentID
        let sibling = rows[(index + 1)...].first { $0.parentID == parent }?.id
        let children = Dictionary(grouping: rows, by: \.parentID)
        var selected = Set<UUID>()
        var pending = [rootID]
        while let id = pending.popLast(), selected.insert(id).inserted {
            for child in children[id] ?? [] { pending.append(child.id) }
        }
        var copy = self
        copy.revision = UUID()
        // Private recovery copies carry only their own subtree, never outside asset paths.
        if copy.hierarchical {
            copy.schema = Policy.enrichedSchema
            copy.wikiSlots = nil
        }
        copy.folderRecovery = FolderRecovery(rootID: rootID, parentID: parent, nextSiblingID: sibling)
        copy.folders = rows.compactMap { row in
            guard selected.contains(row.id) else { return nil }
            var item = row
            if item.id == rootID { item.parentID = nil }
            return item
        }
        func inFolder(_ page: LibraryFormat.Page) -> Bool {
            page.folderID.map(selected.contains) ?? false
        }
        copy.documents = documents.filter(inFolder)
        copy.prepareForWrite()
        try copy.validate()

        folders = rows.filter { !selected.contains($0.id) }
        documents.removeAll(where: inFolder)
        revision = UUID()
        prepareForWrite()
        try validate()
        return copy
    }

    /// The destination may have changed since deletion. Merge into the current
    /// snapshot, preserving unrelated edits. An ID or sibling collision aborts.
    mutating func restoreFolder(_ copy: Self) throws {
        guard folderRecovery == nil, copy.id == id, let metadata = copy.folderRecovery else {
            throw Problem("该副本不是当前知识库的文件夹备份。")
        }
        guard documents.count + copy.documents.count <= Policy.maxTopics else {
            throw Problem("恢复后超过 \(Policy.maxTopics) 篇文档，未修改知识库。")
        }
        var rows = hierarchy
        let existing = Set(rows.map(\.id))
        let pages = Set(documents.map(\.id))
        guard !copy.hierarchy.contains(where: { existing.contains($0.id) }),
              !copy.documents.contains(where: { pages.contains($0.id) }) else {
            throw Problem("部分文件夹或文档已存在，未覆盖现有内容。")
        }
        var incoming = copy.hierarchy
        guard let root = incoming.firstIndex(where: { $0.id == metadata.rootID }) else { throw LibraryFormat.invalid }
        let parent = metadata.parentID.flatMap { existing.contains($0) ? $0 : nil }
        incoming[root].parentID = parent
        if parent != metadata.parentID {
            incoming[root].profile?.order = nil
        } else if let rank = incoming[root].profile?.order {
            let occupied = rows.compactMap { $0.parentID == parent ? $0.profile?.order : nil }
            incoming[root].profile?.order = try Details.restoredRank(rank, occupied: occupied, in: Details.folderRanks)
        }
        let position = rows.firstIndex { $0.parentID == parent && $0.id == metadata.nextSiblingID } ?? rows.endIndex
        rows.insert(contentsOf: incoming, at: position)
        folders = rows
        documents.insert(contentsOf: copy.documents, at: documents.startIndex)
        revision = UUID()
        prepareForWrite()
        try validate()
    }
}
