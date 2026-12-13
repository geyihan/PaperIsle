import Foundation
import Darwin
import OSLog
import IsleCore

/// Per-destination files keep a broken or disconnected association isolated.
struct FolderSyncStore: Sendable {
    typealias Record = FolderSync.Record
    private typealias Settings = FolderSync.Settings
    private enum Mode {
        static let directory = ImportScan.Limits.directory
        static let readOnly = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        static let staging = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
        static let privateDirectory = mode_t(S_IRWXU)
        static let privateFile = mode_t(S_IRUSR | S_IWUSR)
        static let busy = Problem("访达关联正由另一个窗口修改，请重新检查。")
        static let unavailable = Problem("无法读写本机关联目录，请确认目录权限和剩余空间。")
    }

    let target: FolderSync.Target
    let home: URL

    init(target: FolderSync.Target, home: URL = Desktop.home) {
        self.target = target
        self.home = home
    }

    private func parent() throws -> Int32 {
        guard home.isFileURL, home.host == nil || home.host == "" || home.host == ImportScan.Limits.allowedHost,
              home.path.hasPrefix(Settings.separator), home.path != Settings.separator,
              home.path.utf8.count < Int(PATH_MAX), !home.pathComponents.contains(ImportScan.Limits.parent),
              home.path.rangeOfCharacter(from: .controlCharacters) == nil else { throw Mode.unavailable }
        let path = home.path
        let alias = home.pathComponents.dropFirst().first.map(ImportScan.Limits.privateAliases.contains) ?? false
        let canonical = alias ? Settings.separator + ImportScan.Limits.privateRoot + path : path
        let homeFD = open(canonical, Mode.directory)
        guard homeFD >= 0 else { throw Mode.unavailable }
        defer { close(homeFD) }
        guard mkdirat(homeFD, Settings.directory, Mode.privateDirectory) == 0 || errno == EEXIST else { throw Mode.unavailable }
        let descriptor = openat(homeFD, Settings.directory, Mode.directory)
        guard descriptor >= 0 else { throw Mode.unavailable }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid() else {
            close(descriptor)
            throw Mode.unavailable
        }
        return descriptor
    }

    private func read(_ directory: Int32) throws -> Record? {
        let fd = openat(directory, target.filename, Mode.readOnly)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Settings.malformed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= Settings.recordSize else {
            throw Settings.malformed
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try handle.read(upToCount: Int(info.st_size) + 1), bytes.count == info.st_size,
              let value = try? JSONDecoder().decode(Record.self, from: bytes) else { throw Settings.malformed }
        try value.validate(for: target)
        return value
    }

    func load() throws -> Record? {
        let directory = try parent()
        defer { close(directory) }
        return try read(directory)
    }

    func replace(_ prior: Record?, with record: Record?) throws {
        try record?.validate(for: target)
        let directory = try parent()
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Mode.busy }
        defer { flock(directory, LOCK_UN) }
        guard try read(directory) == prior else { throw Settings.changed }
        guard let record else {
            guard prior != nil, unlinkat(directory, target.filename, 0) == 0 else { throw Settings.changed }
            Settings.log.info("Removed a local Finder association")
            return
        }
        let contents = try record.encoded()
        let temp = ImportScan.Limits.dot + UUID().uuidString
        let fd = openat(directory, temp, Mode.staging, Mode.privateFile)
        guard fd >= 0 else { throw Mode.unavailable }
        var published = false
        defer {
            if !published { unlinkat(directory, temp, 0) }
            close(fd)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: contents)
        try handle.synchronize()
        let flags = prior == nil ? UInt32(RENAME_EXCL) : 0
        guard try read(directory) == prior, renameatx_np(directory, temp, directory, target.filename, flags) == 0 else {
            throw Settings.changed
        }
        published = true
        Settings.log.info("Saved Finder association, fingerprint count \(record.digests.count)")
    }
}
