import Foundation
import os
import IsleCore

/// A transaction pins the locked folder, not the entire payload. New input is bounded
/// by the batch budget. Previously validated files are read and hashed again on use.
struct StoredFile {
    private enum Payload {
        case disk(LibraryFiles)
        case staged(Data)
    }
    private let payload: Payload
    let count: Int
    let digest: String

    init(checked bytes: Data, digest: String, from folder: LibraryFiles) {
        payload = .disk(folder)
        count = bytes.count
        self.digest = digest
    }

    init(staging bytes: Data) {
        payload = .staged(bytes)
        count = bytes.count
        digest = LibraryFormat.sha(bytes)
    }

    func read(_ path: String) throws -> Data {
        switch payload {
        case .staged(let bytes): return bytes
        case .disk(let folder): return try checkedRead(path, from: folder)
        }
    }

    func checkedRead(_ path: String, from folder: LibraryFiles) throws -> Data {
        let data = try folder.read(path, limit: count)
        guard data.count == count, LibraryFormat.sha(data) == digest else { throw LibraryFormat.changed }
        return data
    }
}

/// Reopening a library and editing metadata can reuse text extraction during this
/// process. Only verified content enters the cache and file extensions stay distinct.
enum ExtractionCache {
    private enum Limits {
        static let bytes = 24 * Policy.mebibyte
        static let entries = 1_024
    }
    private final class Result: NSObject {
        let segments: [Segment]
        init(_ segments: [Segment]) { self.segments = segments }
    }
    // The non-Sendable NSCache never escapes its lock. Only value types cross it.
    private static let cache = OSAllocatedUnfairLock(uncheckedState: {
        let cache = NSCache<NSString, Result>()
        cache.totalCostLimit = Limits.bytes
        cache.countLimit = Limits.entries
        return cache
    }())

    static func segments(_ data: Data, item: LibraryFormat.Original,
                         origin: AttachmentFormat.Origin = .newImport) throws -> [Segment] {
        // A compatibility read may never authorize a new import of the same bytes.
        let key = AttachmentFormat.kind(ext: item.ext) == .word ? origin.rawValue + item.path : item.path
        let hit = cache.withLock { $0.object(forKey: key as NSString)?.segments }
        if let hit { return hit }
        let segments = try LibraryFormat.segments(data, ext: item.ext, origin: origin)
        let cost = segments.reduce(0) { $0 + MemoryLayout<Segment>.stride + $1.locator.utf8.count + $1.text.utf8.count }
        cache.withLock { $0.setObject(Result(segments), forKey: key as NSString, cost: cost) }
        return segments
    }
}
