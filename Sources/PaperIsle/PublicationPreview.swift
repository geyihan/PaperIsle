import Foundation
import IsleCore

/// Compare the projected library with the actual destination, never the full source.
/// This keeps out-of-scope documents and private ancestors out of the review.
struct PublicationPreview: Sendable {
    typealias Kind = LibraryBaseline.Change.Kind

    struct Row: Identifiable, Sendable {
        // A document and a folder may legally share the same UUID.
        enum ID: Hashable, Sendable {
            case document(UUID), folder(UUID), library
        }

        let id: ID
        let kind: Kind
        let name: String
        let previousName: String?
        let path: String
    }

    let rows: [Row]
    let additions: Int
    let modifications: Int
    let removals: Int
    let originals: Int
    let retiredOriginals: Int
    let canPublish: Bool
    var shouldWarn: Bool { removals > 0 || retiredOriginals > 0 }

    init(previous: Library?, next: Library) throws {
        guard previous == nil || previous?.id == next.id else {
            throw Problem("发布目录中的知识库已更换，无法比较。")
        }
        let before = previous.map(LibraryIndex.init)
        let after = LibraryIndex(next)
        var grouped = [Kind: [Row]]()
        if let previous, previous.name != next.name {
            grouped[.modified, default: []].append(.init(id: .library, kind: .modified,
                name: next.name, previousName: previous.name, path: "知识库名称"))
        }

        func path(_ parent: UUID?, in index: LibraryIndex?) -> String {
            guard let parent else { return "根目录" }
            return index?.compactPath(to: parent) ?? ""
        }
        for folder in next.folders {
            let old = before?.byID[folder.id]
            guard old != folder else { continue }
            let kind: Kind = old == nil ? .added : .modified
            grouped[kind, default: []].append(.init(id: .folder(folder.id), kind: kind,
                name: folder.name, previousName: old?.name == folder.name ? nil : old?.name,
                path: path(folder.parentID, in: after)))
        }
        for folder in previous?.folders ?? [] where after.byID[folder.id] == nil {
            grouped[.removed, default: []].append(.init(id: .folder(folder.id), kind: .removed,
                name: folder.name, previousName: nil, path: path(folder.parentID, in: before)))
        }

        // Match the subscriber's definition of a changed document, including moves and renamed ancestors.
        if let previous {
            let old = Dictionary(previous.documents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let new = Dictionary(next.documents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for change in LibraryBaseline(previous).changes(in: next) {
                let removed = change.kind == .removed
                let folder = (removed ? old : new)[change.id]?.folderID
                grouped[change.kind, default: []].append(.init(id: .document(change.id), kind: change.kind,
                    name: change.title, previousName: change.previous, path: path(folder, in: removed ? before : after)))
            }
        } else {
            for doc in next.documents {
                grouped[.added, default: []].append(.init(id: .document(doc.id), kind: .added,
                    name: doc.title, previousName: nil, path: path(doc.folderID, in: after)))
            }
        }

        func digests(_ library: Library) -> Set<String> {
            library.documents.reduce(into: Set<String>()) { $0.formUnion($1.sources.map(\.digest)) }
        }
        let current = digests(next)
        originals = current.count
        retiredOriginals = previous.map { digests($0).subtracting(current).count } ?? 0
        additions = grouped[.added]?.count ?? 0
        modifications = grouped[.modified]?.count ?? 0
        removals = grouped[.removed]?.count ?? 0
        rows = [Kind.removed, .modified, .added].flatMap { grouped[$0] ?? [] }
        canPublish = previous == nil || !rows.isEmpty
    }
}
