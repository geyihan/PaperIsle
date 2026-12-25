import Foundation
import IsleCore

extension LibraryStore {
    /// This is the only action that assigns identities to files found outside
    /// the editor. A caller must confirm the exact proposal it displayed.
    package static func confirmIdentity(_ candidate: UUID, in library: Library,
                                        restoring prior: UUID? = nil) throws -> Library {
        guard library.markdownNative, let path = library.pendingIdentities[candidate] else {
            throw MarkdownPolicy.unconfirmed
        }
        let folder = try LibraryFiles(library.root, writing: true)
        let bytes = try folder.read(Policy.manifest, limit: Policy.maxManifest)
        guard let volume = folder.markdown, volume.marker.id == library.id,
              volume.manifest.revision == library.revision, volume.pending[candidate] == path else {
            throw MarkdownPolicy.conflict
        }
        let identity = prior ?? UUID()
        guard identity != library.id, volume.paths[identity] == nil,
              !volume.directories.values.contains(identity),
              !volume.manifest.documents.contains(where: { $0.sources.contains { $0.id == identity } }) else {
            throw MarkdownPolicy.duplicate
        }
        let target: String
        let contents: Data
        if let header = volume.headers[candidate] {
            guard header.id == nil, volume.records[identity]?.order == nil else { throw MarkdownPolicy.invalid }
            let text = try header.render(id: identity, tags: header.tags, body: header.body)
            guard try MarkdownHeader(text).id == identity else { throw MarkdownPolicy.invalid }
            target = path
            contents = Data(text.utf8)
        } else {
            guard volume.directories[path] == candidate, prior == nil else { throw MarkdownPolicy.unconfirmed }
            target = path + MarkdownPolicy.separator + MarkdownPolicy.anchor
            contents = Data(identity.uuidString.utf8)
        }
        let result = try folder.bindIdentity(contents, at: target, original: bytes) {
            let updated = try reopenConfirmed(folder, at: library.root)
            guard updated.id == library.id, updated.markdownNative,
                  folder.markdown?.paths[identity] == path || folder.markdown?.directories[path] == identity
            else { throw MarkdownPolicy.conflict }
            return updated
        }
        Policy.logger.info("Confirmed Markdown identity, explicitly reattached: \(prior != nil, privacy: .public)")
        return result
    }
}
