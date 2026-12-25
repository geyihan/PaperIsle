import CryptoKit
import Darwin
import Foundation
import IsleCore

/// Only a definite absence permits ordinary import, sync or local cache writes.
/// Use the caller's open directory so a rename cannot redirect the check.
package enum LibraryLocation {
    package enum Marker { case absent, present, unreadable }

    package static func marker(in directory: Int32) -> Marker {
        var info = stat()
        if fstatat(directory, Policy.manifest, &info, AT_SYMLINK_NOFOLLOW) == 0 { return .present }
        return errno == ENOENT ? .absent : .unreadable
    }

    package static func isReservedFile(_ url: URL) -> Bool {
        url.lastPathComponent == Policy.manifest
    }

    /// A pending first publication may not have created its destination yet.
    /// If inspection fails, let the caller perform a full, validated load.
    package static func manifestIsMissing(at root: URL) -> Bool {
        guard root.isFileURL else { return false }
        var info = stat()
        return lstat(root.appending(path: Policy.manifest).path, &info) != 0 && errno == ENOENT
    }

    /// History owns its private directory lock and supplies a bounded, no-follow reader.
    package static func archiveChecksum(read: (String, Int) throws -> Data) rethrows -> Data {
        let manifest = try read(Policy.manifest, Policy.maxManifest)
        return Data(SHA256.hash(data: manifest))
    }

    /// Check the single-document export before removing an owned history entry.
    /// Unexpected contents must be preserved, even if the library itself still loads.
    package static func matchesArchive(at url: URL, library: Library, record: String) throws -> Bool {
        guard url.isFileURL, url == library.root, library.documents.count == 1,
              let document = library.documents.first else { return false }
        let fs = FileManager.default
        let allowed: Set<String> = [record, Policy.manifest, LibraryFormat.wiki, Policy.originals]
        guard Set(try fs.contentsOfDirectory(atPath: url.path)).isSubset(of: allowed),
              try fs.contentsOfDirectory(atPath: url.appending(path: LibraryFormat.wiki).path).count == 1,
              try fs.contentsOfDirectory(atPath: url.appending(path: Policy.originals).path).count == document.sources.count
        else { return false }
        return true
    }
}
