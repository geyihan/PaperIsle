import Foundation
import IsleCore

enum MigrationContent {
    private static let invalid = Problem("迁移副本与原库内容不一致，已停止切换。")

    static func verify(_ source: Library, _ native: Library) throws {
        try Task.checkCancellation()
        guard !source.markdownNative,
              native.markdownNative,
              native.hierarchical,
              source.pendingIdentities.isEmpty,
              native.pendingIdentities.isEmpty,
              source.id == native.id,
              source.name == native.name,
              source.folders == native.folders,
              source.documents.count == native.documents.count else {
            throw invalid
        }

        var reservedIDs = Set([source.id])
        for folder in source.folders {
            try Task.checkCancellation()
            guard reservedIDs.insert(folder.id).inserted else { throw invalid }
        }

        var nativeByID = Dictionary<UUID, Document>(minimumCapacity: native.documents.count)
        for document in native.documents {
            try Task.checkCancellation()
            guard !reservedIDs.contains(document.id),
                  nativeByID.updateValue(document, forKey: document.id) == nil else {
                throw invalid
            }
        }

        for original in source.documents {
            try Task.checkCancellation()
            guard let migrated = nativeByID.removeValue(forKey: original.id),
                  original.title.utf8.elementsEqual(migrated.title.utf8),
                  original.body.utf8.elementsEqual(migrated.body.utf8),
                  original.tags == migrated.tags,
                  original.attributes == migrated.attributes,
                  original.sources == migrated.sources,
                  original.position == migrated.position,
                  original.folderID == migrated.folderID,
                  original.references.allSatisfy({ migrated.references[$0.key] == $0.value }) else {
                throw invalid
            }
        }

        guard nativeByID.isEmpty else { throw invalid }
    }
}
