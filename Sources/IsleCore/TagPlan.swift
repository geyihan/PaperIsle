import Foundation
import OSLog

/// The same projection drives the preview and the commit under the library lock.
/// Removing an element from updates means no change. An empty array removes the last tag.
package struct TagPlan: Sendable {
    package enum Kind: Sendable { case rename, merge, delete }

    package let source: String
    package let destination: String?
    package let kind: Kind
    package let updates: [UUID: [String]]
    package let overlapping: Int

    package var change: LibraryChange {
        if let destination { return .renameTag(source, destination) }
        return .deleteTag(source)
    }

    package init(_ change: LibraryChange, in library: Library) throws {
        try self.init(change, rows: library.documents.map { ($0.id, $0.tags) })
    }

    private static let maxBytes = Policy.maxTagName * MemoryLayout<Unicode.Scalar>.size

    private static func label(_ text: String) throws -> String {
        guard text.utf8.count <= maxBytes, text.rangeOfCharacter(from: .controlCharacters) == nil,
              let label = try Organization.tags([text]).first else {
            throw Problem("单个标签过长或包含控制字符。")
        }
        return label
    }

    package init(_ change: LibraryChange, rows: [(UUID, [String])]) throws {
        let original: String, replacement: String?
        switch change {
        case let .renameTag(old, new):
            original = try Self.label(old)
            replacement = try Self.label(new)
        case let .deleteTag(old):
            original = try Self.label(old)
            replacement = nil
        default:
            throw LibraryFormat.invalid
        }
        guard rows.count <= Policy.maxTopics else { throw LibraryFormat.invalid }

        let sourceKey = Organization.key(original)
        let targetKey = replacement.map(Organization.key)
        var sourceName: String?, targetName: String?
        var affected = [(id: UUID, labels: [String], index: Int, hasTarget: Bool)]()
        var seen = Set<UUID>()
        for (id, labels) in rows {
            try Task.checkCancellation()
            guard seen.insert(id).inserted, labels.count <= Policy.maxTags else { throw LibraryFormat.invalid }
            var sourceIndex: Int?
            var hasTarget = false
            for (index, label) in labels.enumerated() {
                let key = Organization.key(label)
                if key == sourceKey {
                    guard sourceIndex == nil else { throw LibraryFormat.invalid }
                    sourceIndex = index
                    sourceName = sourceName ?? label
                } else if key == targetKey {
                    guard !hasTarget else { throw LibraryFormat.invalid }
                    hasTarget = true
                    targetName = targetName ?? label
                }
            }
            if let sourceIndex { affected.append((id, labels, sourceIndex, hasTarget)) }
        }
        guard let sourceName else { throw Problem("原标签已不存在，请刷新后重新选择。") }

        // The sidebar also chooses the first spelling encountered in document order.
        let resolved = targetName ?? replacement
        var changes = [UUID: [String]]()
        var duplicates = 0
        for row in affected {
            try Task.checkCancellation()
            var labels = row.labels
            if let resolved, !row.hasTarget {
                labels[row.index] = resolved
            } else {
                if row.hasTarget { duplicates += 1 }
                labels.remove(at: row.index)
            }
            guard labels != row.labels else { continue }
            guard try Organization.tags(labels) == labels else { throw LibraryFormat.invalid }
            changes[row.id] = labels
        }
        guard !changes.isEmpty else { throw Problem("修改后的标签与原标签相同。") }
        source = sourceName
        destination = resolved
        kind = resolved == nil ? .delete : (targetName == nil ? .rename : .merge)
        updates = changes
        overlapping = duplicates
        Policy.logger.info("Prepared tag change for \(changes.count, privacy: .public) documents, overlaps \(duplicates, privacy: .public)")
    }
}
