import Foundation
import IsleCore

extension LibraryStore {
    /// Verify the exact bytes passed to the system previewer. Reuse the import
    /// reader's no-symlink path walk, byte budget and immutable digest check.
    package static func attachmentPreviewBytes(at url: URL, for source: Source) throws -> Data {
        let item = LibraryFormat.Original(source)
        try item.validate()
        guard url.lastPathComponent == (item.path as NSString).lastPathComponent else { throw LibraryFormat.changed }
        let bytes = try LibraryFiles.readImport(url)
        guard LibraryFormat.sha(bytes) == source.digest else { throw LibraryFormat.changed }
        return bytes
    }
}
