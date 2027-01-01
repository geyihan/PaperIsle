import Foundation

/// A selection is only a view for comparison. Writes require the original
/// library snapshot and the store must recheck its identity under the write lock.
package protocol LibraryReading {
    static func load(at root: URL) throws -> Library
    static func loadSelection(at root: URL, ids: Set<UUID>) throws -> Library
    static func loadSelection(in library: Library, ids: Set<UUID>) throws -> Library
}

package extension LibraryReading {
    static func loadSelection(in library: Library, ids: Set<UUID>) throws -> Library {
        try loadSelection(at: library.root, ids: ids)
    }
}

package enum ImageMovePolicy: Sendable { case move, keep }

package protocol DocumentWriting {
    static func save(_ document: Document, in library: Library, importing files: [URL],
                     removing removedIDs: Set<UUID>, links: WikiLinks.Resolution,
                     images: [NoteImage], imagePolicy: ImageMovePolicy) throws -> Library
}

/// Only the authority that supplies a reader chooses its root and scope.
/// Equality of request snapshots includes the grant generation, independently
/// of the manifest revision checked after building a response.
package protocol AuthorizedLibraryReader: Equatable {
    var id: UUID { get }
    var imagePreviews: Bool { get }
    func load() throws -> Library
    func loadImage(document: UUID, source: UUID, revision: UUID?) throws -> AuthorizedImage?
    func verifyRevision(_ revision: UUID) throws
}

package struct AuthorizedImage {
    package let revision: UUID
    package let name: String
    package let bytes: Data

    package init(revision: UUID, name: String, bytes: Data) {
        self.revision = revision
        self.name = name
        self.bytes = bytes
    }
}
