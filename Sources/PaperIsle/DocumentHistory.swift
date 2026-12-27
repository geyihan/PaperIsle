import Foundation
import CryptoKit
import Darwin
import OSLog
import IsleCore
import IsleStorage

/// Every archive is a self-contained one-document library. The original identity lives only in
/// the private record. Archive filenames and all three directory names are generated locally.
enum DocumentHistory {
    enum PolicyValues {
        static let directory = "History"
        static let record = "version.json"
        static let schema = 1
        static let retained = 20
        static let scanLimit = 4 * retained
        static let recordBytes = 8 * 1024
        static let log = Logger(subsystem: Policy.subsystem, category: "document-history")
        static let invalid = Problem("历史记录无效或文件已变化，未覆盖当前文档。")
        static let inaccessible = Problem("无法访问本机历史目录，请检查路径、文件类型与权限。")
        static let busy = Problem("历史记录正在使用中，请稍后重试。")
    }

    struct Record: Identifiable, Codable, Hashable, Sendable {
        let id: UUID
        let key: EntryKey
        let created: Date
        let title: String
        let sourceCount: Int
        fileprivate let schema: Int
        fileprivate let archiveID: UUID
        fileprivate let revision: UUID
        fileprivate let checksum: Data

        fileprivate func validate(_ expected: UUID, for owner: EntryKey) throws {
            guard id == expected, key == owner, schema == PolicyValues.schema, archiveID != key.library,
                  checksum.count == SHA256.byteCount, (0...Policy.maxFiles).contains(sourceCount),
                  (Date.distantPast...Date.distantFuture).contains(created),
                  title.utf8.count <= Policy.maxName * MemoryLayout<Unicode.Scalar>.size,
                  try title.checked("历史标题", limit: Policy.maxName) == title else {
                throw PolicyValues.invalid
            }
        }
    }

    struct Listing: Sendable {
        var records: [Record] = []
        var rejected = 0
    }

    static func list(_ key: EntryKey, at home: URL = Desktop.home) throws -> Listing {
        guard let directory = try HistoryDirectory(key: key, home: home, writing: false) else { return Listing() }
        return try directory.list()
    }

    static func preview(_ record: Record, for key: EntryKey, at home: URL = Desktop.home) throws -> Document {
        guard let directory = try HistoryDirectory(key: key, home: home, writing: false),
              let document = try directory.load(record).documents.first else { throw PolicyValues.invalid }
        return document
    }

    static func save(_ document: Document, in library: Library, importing files: [URL] = [],
                     removing removedIDs: Set<UUID> = [], links: WikiLinks.Resolution = .automatic,
                     images: [NoteImage] = [], imagePolicy: ImageMovePolicy = .move,
                     at home: URL = Desktop.home, writer: any DocumentWriting.Type = LibraryStore.self,
                     beforeWrite: () throws -> Void = {}) throws -> Library {
        func write() throws -> Library {
            try writer.save(document, in: library, importing: files, removing: removedIDs,
                            links: links, images: images, imagePolicy: imagePolicy)
        }
        guard let original = library.documents.first(where: { $0.id == document.id }) else {
            try beforeWrite()
            return try write()
        }
        return try change(original, in: library, at: home, beforeWrite: beforeWrite) { _ in try write() }
    }

    static func restore(_ record: Record, in library: Library, at home: URL = Desktop.home) throws -> Library {
        guard record.key.library == library.id,
              let original = library.documents.first(where: { $0.id == record.key.document }) else {
            throw PolicyValues.invalid
        }
        return try change(original, in: library, at: home) { directory in
            let archive = try directory.load(record)
            return try LibraryStore.replaceDocument(original.id, in: library, from: archive)
        }
    }

    // Publish the old state before changing the live manifest. A crash can leave a redundant copy,
    // but never a newly committed edit without a corresponding checkpoint.
    private static func change(_ old: Document, in library: Library, at home: URL,
                               beforeWrite: () throws -> Void = {},
                               write: (HistoryDirectory) throws -> Library) throws -> Library {
        let trace = UUID().uuidString
        let key = EntryKey(library: library.id, document: old.id)
        PolicyValues.log.info("History checkpoint start \(trace, privacy: .public)")
        do {
            try Task.checkCancellation()
            guard let directory = try HistoryDirectory(key: key, home: home, writing: true) else {
                throw PolicyValues.inaccessible
            }
            let prior = try directory.list()
            let snapshot = try directory.capture(old, in: library)
            var keep = false
            defer { if !keep { directory.retire(snapshot) } }
            try Task.checkCancellation()
            // A rejected check after a slow export has never entered the writer.
            // Retire only this tentative checkpoint, even for native Markdown.
            try beforeWrite()
            let result: Library
            do {
                result = try write(directory)
            } catch {
                // A native writer can fail on readback after replacing the file.
                // Retire the checkpoint only if we can confirm the prior revision.
                if library.markdownNative {
                    let disk = try? LibraryStore.loadSelection(at: library.root, ids: [old.id],
                                                               expectedLibraryID: library.id)
                    keep = disk?.markdownNative != true || disk?.id != library.id || disk?.revision != library.revision
                    PolicyValues.log.info("History verification after failure \(trace, privacy: .public), kept \(keep)")
                }
                throw error
            }
            keep = result.revision != library.revision
            if keep {
                for item in prior.records.dropFirst(PolicyValues.retained - 1) {
                    directory.retire(item)
                }
            }
            PolicyValues.log.info("History checkpoint complete \(trace, privacy: .public), kept \(keep)")
            return result
        } catch {
            PolicyValues.log.error("History checkpoint failed \(trace, privacy: .public)")
            throw error
        }
    }
}

private final class HistoryDirectory {
    typealias Settings = DocumentHistory.PolicyValues
    typealias Record = DocumentHistory.Record
    private enum Mode {
        static let directory = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY
        static let read = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        static let create = O_WRONLY | O_EXCL | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY
        static let permissions = mode_t(S_IRWXU)
        static let aliases = ["/tmp/", "/var/", "/etc/"]
        static let privateRoot = "/private"
        static let local = "localhost"
    }

    private let root: URL
    private let key: EntryKey
    private let lock: Int32

    init?(key: EntryKey, home: URL, writing: Bool) throws {
        let raw = home.path
        guard home.isFileURL, home.host == nil || home.host == "" || home.host == Mode.local,
              home.user == nil, home.password == nil, home.port == nil, home.query == nil, home.fragment == nil,
              raw.hasPrefix("/"), raw != "/", raw.utf8.count < Int(PATH_MAX),
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              !home.pathComponents.contains("."), !home.pathComponents.contains("..") else {
            throw Settings.inaccessible
        }
        let normalized = Mode.aliases.contains(where: raw.hasPrefix) ? Mode.privateRoot + raw : raw
        var path = URL(fileURLWithPath: normalized, isDirectory: true)
        var fd = open(normalized, Mode.directory)
        guard fd >= 0 else { throw Settings.inaccessible }
        defer { if fd >= 0 { close(fd) } }
        for component in [Settings.directory, key.library.uuidString, key.document.uuidString] {
            guard LibraryLocation.marker(in: fd) == .absent else {
                throw Settings.inaccessible
            }
            if writing, mkdirat(fd, component, Mode.permissions) != 0, errno != EEXIST { throw Settings.inaccessible }
            let child = openat(fd, component, Mode.directory)
            if child < 0, !writing, errno == ENOENT { return nil }
            guard child >= 0 else { throw Settings.inaccessible }
            close(fd)
            fd = child
            path.append(path: component, directoryHint: .isDirectory)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & (S_IRWXG | S_IRWXO) == 0 else {
                throw Settings.inaccessible
            }
        }
        guard LibraryLocation.marker(in: fd) == .absent else {
            throw Settings.inaccessible
        }
        let flags = writing ? LOCK_EX : LOCK_SH
        guard flock(fd, flags | LOCK_NB) == 0 else { throw Settings.busy }
        self.root = path
        self.key = key
        self.lock = fd
        fd = -1
    }

    deinit {
        flock(lock, LOCK_UN)
        close(lock)
    }

    private func destination(_ id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func data(_ id: UUID, _ name: String, limit: Int) throws -> Data {
        let fd = openat(lock, id.uuidString + "/" + name, Mode.read)
        guard fd >= 0 else { throw Settings.invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_size > 0, info.st_size <= limit else { throw Settings.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try handle.read(upToCount: Int(info.st_size) + 1),
              bytes.count == Int(info.st_size) else { throw Settings.invalid }
        return bytes
    }

    private func checksum(_ id: UUID) throws -> Data {
        try LibraryLocation.archiveChecksum { try data(id, $0, limit: $1) }
    }

    private func record(_ id: UUID) throws -> Record {
        let bytes = try data(id, Settings.record, limit: Settings.recordBytes)
        let item = try JSONDecoder().decode(Record.self, from: bytes)
        try item.validate(id, for: key)
        return item
    }

    func list() throws -> DocumentHistory.Listing {
        var result = DocumentHistory.Listing()
        var scanError: Error?
        let manager = FileManager.default
        guard let iterator = manager.enumerator(at: root, includingPropertiesForKeys: nil,
                                              options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
                                              errorHandler: { _, error in scanError = error; return false }) else {
            throw Settings.inaccessible
        }
        for case let url as URL in iterator {
            try Task.checkCancellation()
            guard result.records.count + result.rejected < Settings.scanLimit else {
                throw Problem("本机历史目录中条目异常，已暂停写入。")
            }
            guard let id = UUID(uuidString: url.lastPathComponent), url.lastPathComponent == id.uuidString,
                  let snapshot = try? record(id) else { result.rejected += 1; continue }
            result.records.append(snapshot)
        }
        if scanError != nil { throw Settings.inaccessible }
        result.records.sort { a, b in
            a.created == b.created ? a.id.uuidString < b.id.uuidString : a.created > b.created
        }
        return result
    }

    func load(_ item: Record) throws -> Library {
        guard item.key == key, try record(item.id) == item, try checksum(item.id) == item.checksum else {
            throw Settings.invalid
        }
        let archive = try LibraryStore.load(at: destination(item.id))
        guard archive.id == item.archiveID, archive.revision == item.revision, archive.documents.count == 1,
              let doc = archive.documents.first, doc.id == key.document, doc.title == item.title,
              doc.sources.count == item.sourceCount, try checksum(item.id) == item.checksum else {
            throw Settings.invalid
        }
        return archive
    }

    func capture(_ old: Document, in library: Library) throws -> Record {
        let id = UUID()
        let url = destination(id)
        let archive = try LibraryStore.export(library, to: url, including: [old.id])
        let item = Record(id: id, key: key, created: Date(), title: old.title, sourceCount: old.sources.count,
                          schema: Settings.schema, archiveID: archive.id, revision: archive.revision,
                          checksum: try checksum(id))
        do {
            try item.validate(id, for: key)
            let bytes = try JSONEncoder().encode(item)
            guard bytes.count <= Settings.recordBytes else { throw Settings.invalid }
            let fd = openat(lock, id.uuidString + "/" + Settings.record, Mode.create, mode_t(Desktop.privateFileMode))
            guard fd >= 0 else { throw Settings.inaccessible }
            defer { close(fd) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            guard try record(id) == item else { throw Settings.invalid }
            return item
        } catch {
            // The unique archive was just created by this operation.
            removeIfOwned(url, archive: archive)
            throw error
        }
    }

    /// Only remove intact archives containing the expected files. Keep unknown, moved or damaged
    /// content for inspection. Cleanup is deliberately non-throwing after a successful live write.
    func retire(_ item: Record) {
        do {
            let archive = try load(item)
            removeIfOwned(destination(item.id), archive: archive)
        } catch { Settings.log.warning("History cleanup skipped for a changed archive") }
    }

    private func removeIfOwned(_ url: URL, archive: Library) {
        do {
            let fs = FileManager.default
            guard try LibraryLocation.matchesArchive(at: url, library: archive, record: Settings.record)
            else { throw Settings.invalid }
            try fs.removeItem(at: url)
        } catch { Settings.log.warning("History cleanup skipped for unexpected archive content") }
    }
}
