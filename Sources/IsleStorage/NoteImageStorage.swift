import Foundation
import IsleCore

extension NoteImage {
    package init(file: URL) throws {
        guard file.isFileURL, Self.isImage(file.lastPathComponent) else { throw Self.invalid }
        try self.init(bytes: LibraryFiles.readImport(file), name: file.lastPathComponent)
    }
}

extension LibraryStore {
    /// Read through the same locked descriptors and checksum checks as source
    /// previews. Never turn an arbitrary link in Markdown into a file URL.
    package static func noteImage(_ source: Source, document: UUID, in library: Library) throws -> Data {
        guard NoteImage.path(for: source) != nil,
              library.documents.contains(where: { $0.id == document && $0.sources.contains(source) })
        else { throw NoteImage.invalid }
        return try verifiedBytes(source, in: library, document: document)
    }
}
