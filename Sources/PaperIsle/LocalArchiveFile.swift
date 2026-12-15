import Foundation
import Darwin
import IsleCore
import OSLog

/// Takes ownership of an independently opened descriptor, including on error.
/// Another process can inherit a reference before exec closes it. Explicitly
/// release the flock at the end of this operation, even on validation failure.
final class LocalExclusiveLock {
    let descriptor: Int32
    private let log: Logger

    init(taking fd: Int32, busy: Problem, unavailable: Problem, log: Logger) throws {
        guard fd >= .zero else { throw unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == .zero else {
            let code = errno
            close(fd)
            log.warning("Local lock unavailable, errno \(code, privacy: .public)")
            throw code == EWOULDBLOCK ? busy : unavailable
        }
        self.descriptor = fd
        self.log = log
    }

    deinit {
        if flock(descriptor, LOCK_UN) != .zero {
            let code = errno
            log.error("Local unlock failed, errno \(code, privacy: .public)")
        }
        close(descriptor)
    }
}

protocol LocalArchivePolicy {
    static var file: String { get }
    static var maxBytes: Int { get }
    static var unavailable: Problem { get }
    static var stale: Problem { get }
}

extension TemplatePolicy: LocalArchivePolicy {}

private enum ArchiveMode {
    static let readOnly = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
    static let reportChanges: DispatchSource.FileSystemEvent = [.write, .extend, .rename, .delete, .revoke]
    static let staging = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
    static let lock = O_RDWR | O_CREAT | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
    static let privateFile = mode_t(S_IRUSR | S_IWUSR)
}

/// One private regular file per feature. Keep the directory descriptor pinned for
/// compare-and-replace. A publisher also holds the lock between its two writes.
final class LocalArchiveFile<Settings: LocalArchivePolicy> {
    private typealias Mode = ArchiveMode
    private let directory: Int32
    private let path: String

    init(home: URL) throws {
        typealias Limits = ImportScan.Limits
        let raw = home.path
        guard home.isFileURL, home.host == nil || home.host == "" || home.host == Limits.allowedHost,
              home.user == nil, home.password == nil, home.port == nil, home.query == nil, home.fragment == nil,
              raw.hasPrefix(Limits.root), raw != Limits.root, raw.rangeOfCharacter(from: .controlCharacters) == nil,
              !home.pathComponents.contains(Limits.dot), !home.pathComponents.contains(Limits.parent) else {
            throw Settings.unavailable
        }
        let alias = home.pathComponents.dropFirst().first.map(Limits.privateAliases.contains) ?? false
        let path = alias ? Limits.root + Limits.privateRoot + raw : raw
        guard path.utf8.count < Int(PATH_MAX) else { throw Settings.unavailable }
        let fd = open(path, Limits.directory)
        guard fd >= 0 else { throw Settings.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid() else {
            close(fd)
            throw Settings.unavailable
        }
        self.path = path
        directory = fd
    }

    deinit { close(directory) }

    func read() throws -> Data? {
        let fd = openat(directory, Settings.file, Mode.readOnly)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Settings.unavailable }
        defer { close(fd) }
        let count = try checkedSize(fd)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try handle.read(upToCount: count + 1), bytes.count == count else {
            throw Settings.unavailable
        }
        return bytes
    }

    private func checkedSize(_ fd: Int32) throws -> Int {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_size > 0, info.st_size <= Settings.maxBytes else {
            throw Settings.unavailable
        }
        return Int(info.st_size)
    }

    /// Pin the same private regular file as read(). A replacement unlinks
    /// that inode, so the caller must reopen the monitor after notification.
    func observeChanges(_ notify: @escaping @Sendable () -> Void) throws -> DispatchSourceFileSystemObject {
        let fd = openat(directory, Settings.file, Mode.readOnly)
        guard fd >= .zero else { throw Settings.unavailable }
        do { _ = try checkedSize(fd) }
        catch { close(fd); throw error }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: Mode.reportChanges,
                                                               queue: .main)
        source.setCancelHandler { close(fd) }
        source.setEventHandler(handler: notify)
        source.activate()
        return source
    }

    private func owns(_ fd: Int32, in parent: Int32, name: String) -> Bool {
        var opened = stat(), current = stat()
        return fstat(fd, &opened) == 0 && fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            opened.st_dev == current.st_dev && opened.st_ino == current.st_ino &&
            (opened.st_mode & S_IFMT != S_IFREG || opened.st_nlink == 1)
    }

    func publish(_ data: Data, replacing baseline: Data?) throws {
        try exclusively { try replaceLocked(data, replacing: baseline) }
    }

    func exclusively<T>(_ work: () throws -> T) throws -> T {
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Problem("本机资料目录正忙，请稍后重试。") }
        defer { flock(directory, LOCK_UN) }
        return try work()
    }

    func replaceLocked(_ data: Data, replacing baseline: Data?) throws {
        guard !data.isEmpty, data.count <= Settings.maxBytes else { throw Settings.unavailable }
        let temp = ImportScan.Limits.dot + UUID().uuidString
        let fd = openat(directory, temp, Mode.staging, Mode.privateFile)
        guard fd >= 0 else { throw Settings.unavailable }
        var committed = false
        defer {
            if !committed, owns(fd, in: directory, name: temp) { unlinkat(directory, temp, 0) }
            close(fd)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        let flags = baseline == nil ? UInt32(RENAME_EXCL) : 0
        guard try read() == baseline, owns(directory, in: AT_FDCWD, name: path),
              owns(fd, in: directory, name: temp),
              renameatx_np(directory, temp, directory, Settings.file, flags) == 0 else { throw Settings.stale }
        committed = true
    }
}

extension LocalArchiveFile where Settings == OmniWriteCheckpoint.Policy {
    /// Only the OmniFocus checkpoint has a long-lived lease. Its fixed sibling
    /// is opened relative to the same pinned directory as the reservation.
    func acquireOmniWriteLock() throws -> LocalExclusiveLock {
        guard owns(directory, in: AT_FDCWD, name: path) else { throw Settings.unavailable }
        let fd = openat(directory, Settings.lockName, Mode.lock, Mode.privateFile)
        guard fd >= .zero else { throw Settings.unavailable }
        var info = stat()
        guard fstat(fd, &info) == .zero, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size == .zero,
              info.st_mode & (S_IRWXG | S_IRWXO) == .zero else {
            close(fd)
            throw Settings.unavailable
        }
        let lock = try LocalExclusiveLock(taking: fd, busy: Settings.concurrent,
                                          unavailable: Settings.unavailable, log: OmniWritePolicy.log)
        guard owns(directory, in: AT_FDCWD, name: path),
              owns(fd, in: directory, name: Settings.lockName) else { throw Settings.unavailable }
        return lock
    }
}

