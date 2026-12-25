import CryptoKit
import Foundation
import IsleCore

/// Hints live only between a refresh and the user's decision. Neither a
/// matching file name nor a matching digest is authority to bind an ID.
enum MarkdownIdentityHints {
    static let maximum = 8

    private struct Location: Hashable {
        let folder: UUID?
        let title: String
        init(_ document: Document) {
            folder = document.folderID
            title = Organization.key(document.title)
        }
    }

    static func proposals(prior: Library, current: Library) throws -> [UUID: [UUID]] {
        guard prior.markdownNative, current.markdownNative,
              prior.id == current.id, prior.root == current.root,
              !current.pendingIdentities.isEmpty else { return [:] }
        let available = Set(current.documents.map(\.id))
        var places = [Location: [UUID]](), digests = [SHA256.Digest: [UUID]]()
        for doc in prior.documents where prior.pendingIdentities[doc.id] == nil && !available.contains(doc.id) {
            try Task.checkCancellation()
            places[Location(doc), default: []].append(doc.id)
            digests[SHA256.hash(data: Data(doc.body.utf8)), default: []].append(doc.id)
        }
        var result = [UUID: [UUID]]()
        for doc in current.documents where current.pendingIdentities[doc.id] != nil {
            try Task.checkCancellation()
            let path = places[Location(doc)] ?? []
            let contents = digests[SHA256.hash(data: Data(doc.body.utf8))] ?? []
            // Do not truncate an ambiguous set into a seemingly unique choice.
            guard path.count <= maximum, contents.count <= maximum else { continue }
            let candidates = Set(path).union(contents)
            guard !candidates.isEmpty, candidates.count <= maximum else { continue }
            result[doc.id] = candidates.sorted { $0.uuidString < $1.uuidString }
        }
        return result
    }
}
