import Darwin
import Foundation
import IsleCore
import IsleStorage
import OSLog

private typealias Limits = OCRCachePolicy

/// All names are generated from validated digests or staging UUIDs. Keep the
/// directory locked and pinned until the last identity check and atomic rename.
final class OCRCacheDirectory {
    private enum Mode {
        static let directory = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY
        static let reading = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        static let writing = O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW_ANY
        static let folder = mode_t(S_IRWXU)
        static let file = mode_t(S_IRUSR | S_IWUSR)
        static let permissions = mode_t(S_IRWXU | S_IRWXG | S_IRWXO)
        static let here = "."
    }

    struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
        }
    }

    struct Inventory {
        let stamp: Stamp
        let bytes: Int
        let count: Int
    }

    struct File: Equatable {
        let name: String
        let digest: String?
        let bytes: Int
        let stamp: Stamp
        let isPrivate: Bool

        fileprivate init(_ name: String, _ info: stat) throws {
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_size >= 0 else { throw Limits.unavailable }
            self.name = name
            digest = Self.key(name)
            bytes = Int(info.st_size)
            stamp = Stamp(info)
            isPrivate = info.st_mode & Mode.permissions == Mode.file
        }

        static func key(_ name: String) -> String? {
            guard name.hasSuffix(Limits.suffix) else { return nil }
            let key = String(name.dropLast(Limits.suffix.count))
            return Limits.valid(key) ? key : nil
        }

        static func managed(_ name: String) -> Bool {
            if key(name) != nil { return true }
            guard name.hasPrefix(Limits.staging) else { return false }
            let suffix = String(name.dropFirst(Limits.staging.count))
            return UUID(uuidString: suffix)?.uuidString == suffix
        }
    }

    private let home: URL
    private let lock: LocalExclusiveLock
    private var fd: Int32 { lock.descriptor }

    init?(home: URL, create: Bool) throws {
        let parent = try Self.parent(home)
        defer { close(parent) }
        if create, mkdirat(parent, Limits.folder, Mode.folder) != 0, errno != EEXIST { throw Limits.unavailable }
        let directory = openat(parent, Limits.folder, Mode.directory)
        if directory < 0, !create, errno == ENOENT { return nil }
        lock = try LocalExclusiveLock(taking: directory, busy: Limits.busy,
                                      unavailable: Limits.unavailable, log: Limits.log)
        try Self.check(lock.descriptor, in: parent)
        self.home = home
    }

    private static func parent(_ home: URL) throws -> Int32 {
        // Same direct-path, local-volume and system-alias checks as backup output.
        guard let parent = try? BackupDestination.openDirectory(home) else { throw Limits.unavailable }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid() else {
            close(parent)
            throw Limits.unavailable
        }
        return parent
    }

    @discardableResult private static func check(_ directory: Int32, in parent: Int32) throws -> Stamp {
        var root = stat(), linked = stat(), opened = stat()
        guard fstat(parent, &root) == 0, fstat(directory, &opened) == 0,
              fstatat(parent, Limits.folder, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              linked.st_mode & S_IFMT == S_IFDIR, opened.st_uid == geteuid(),
              opened.st_mode & Mode.permissions == Mode.folder, opened.st_dev == root.st_dev,
              opened.st_dev == linked.st_dev, opened.st_ino == linked.st_ino else { throw Limits.unavailable }
        return Stamp(opened)
    }

    @discardableResult private func verifyDirectory() throws -> Stamp {
        let parent = try Self.parent(home)
        defer { close(parent) }
        return try Self.check(fd, in: parent)
    }

    func file(_ name: String) throws -> File? {
        guard File.managed(name) else { throw Limits.invalid }
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw Limits.unavailable }
            return nil
        }
        return try File(name, info)
    }

    func scan(rejectUnsafe: Bool = false) throws -> [File] {
        let copy = openat(fd, Mode.here, Mode.directory)
        guard copy >= 0 else { throw Limits.unavailable }
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw Limits.unavailable
        }
        defer { closedir(stream) }
        var scanned = 0
        var skipped = 0
        var files = [File]()
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let pointer = readdir(stream) else {
                guard errno == 0 else { throw Limits.unavailable }
                break
            }
            scanned += 1
            guard scanned <= Limits.maxScanned else { throw Limits.full }
            var row = pointer.pointee
            let length = Int(row.d_namlen)
            guard length > 0, length < MemoryLayout.size(ofValue: row.d_name),
                  let name = withUnsafeBytes(of: &row.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }),
                  File.managed(name) else { continue }
            do {
                if let entry = try file(name) { files.append(entry) }
            } catch {
                // A linked entry is never opened, followed or unlinked. Refuse
                // to claim that a complete purge succeeded when one exists.
                if rejectUnsafe { throw error }
                skipped += 1
            }
        }
        if skipped > 0 { Limits.log.warning("OCR cache skipped \(skipped, privacy: .public) unsafe entries") }
        return files
    }

    func read(_ entry: File) throws -> Data {
        guard entry.digest != nil, entry.isPrivate, entry.bytes > 0,
              entry.bytes <= Limits.maxFile, try file(entry.name) == entry else { throw Limits.invalid }
        let source = openat(fd, entry.name, Mode.reading)
        guard source >= 0 else { throw Limits.unavailable }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, try File(entry.name, info) == entry else { throw Limits.unavailable }
        let handle = FileHandle(fileDescriptor: source, closeOnDealloc: false)
        guard let bytes = try handle.read(upToCount: entry.bytes + 1), bytes.count == entry.bytes,
              try file(entry.name) == entry else { throw Limits.unavailable }
        return bytes
    }

    func remove(_ entries: [File]) throws {
        guard !entries.isEmpty else { return }
        try verifyDirectory()
        for entry in entries {
            try Task.checkCancellation()
            guard try file(entry.name) == entry, unlinkat(fd, entry.name, 0) == 0 else { throw Limits.unavailable }
        }
    }

    func inventory(bytes: Int, count: Int) throws -> Inventory {
        Inventory(stamp: try verifyDirectory(), bytes: bytes, count: count)
    }

    /// Reuse the directory stamp for consecutive writes by this actor. A new
    /// process, a clear or a changed directory forces a bounded recount.
    func budget(_ previous: Inventory?, replacing old: File?, with size: Int) throws -> (bytes: Int, count: Int) {
        guard size > 0, size <= Limits.maxFile else { throw Limits.full }
        var bytes = 0
        var count = 0
        if let previous, try verifyDirectory() == previous.stamp,
           previous.bytes >= (old?.bytes ?? 0), old == nil || previous.count > 0 {
            bytes = previous.bytes - (old?.bytes ?? 0)
            count = previous.count - (old == nil ? 0 : 1)
        } else {
            let entries = try scan()
            try remove(entries.filter { $0.digest == nil })
            for entry in entries where entry.digest != nil && entry != old {
                guard entry.bytes <= Limits.maxTotal - bytes else { throw Limits.full }
                bytes += entry.bytes
                count += 1
            }
        }
        guard count < Limits.maxFiles, size <= Limits.maxTotal - bytes else { throw Limits.full }
        return (bytes + size, count + 1)
    }

    func publish(_ data: Data, name: String, replacing old: File?) throws {
        guard File.key(name) != nil, !data.isEmpty, data.count <= Limits.maxFile else { throw Limits.invalid }
        let temp = Limits.staging + UUID().uuidString
        let target = openat(fd, temp, Mode.writing, Mode.file)
        guard target >= 0 else { throw Limits.unavailable }
        var committed = false
        defer {
            if !committed, owns(target, named: temp) { unlinkat(fd, temp, 0) }
            close(target)
        }
        let handle = FileHandle(fileDescriptor: target, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try Task.checkCancellation()
        try verifyDirectory()
        let flags = old == nil ? UInt32(RENAME_EXCL) : 0
        guard owns(target, named: temp), try file(name) == old,
              renameatx_np(fd, temp, fd, name, flags) == 0 else { throw Limits.unavailable }
        committed = true
    }

    private func owns(_ target: Int32, named name: String) -> Bool {
        var info = stat()
        guard fstat(target, &info) == 0, let entry = try? File(name, info),
              entry.isPrivate else { return false }
        return (try? file(name)) == entry
    }
}
