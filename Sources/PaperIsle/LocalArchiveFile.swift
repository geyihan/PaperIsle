import Foundation
import Darwin
import IsleCore
import OSLog

/// Takes ownership of an independently opened descriptor, including on error.
/// Another process can inherit a reference before exec closes it. Explicitly
/// release the flock at the end of this operation, even on validation failure.
final class LocalExclusiveLock: Sendable {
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
    static var requiresPrivateMode: Bool { get }
}

extension LocalArchivePolicy {
    // Older archives can predate the private staging mode.
    static var requiresPrivateMode: Bool { false }
}

extension TemplatePolicy: LocalArchivePolicy {}

private enum ArchiveMode {
    static let busy = Problem("本机资料目录正忙，请稍后重试。")
    static let readOnly = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
    static var reportChanges: DispatchSource.FileSystemEvent { [.write, .extend, .rename, .delete, .revoke] }
    static let staging = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
    static let lock = O_RDWR | O_CREAT | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
    static let privateFile = mode_t(S_IRUSR | S_IWUSR)
    static let accessBits = mode_t(S_IRWXU | S_IRWXG | S_IRWXO)
}

/// Settings are replaced atomically, so the lease must live on a stable sibling
/// inode. Never unlink it. This lock is independent of the home directory lock
/// held by a report or a verified document write.
enum SettingsWriteLease: LocalArchivePolicy {
    static let file = Desktop.settings.lastPathComponent
    static let maxBytes = Desktop.maxSettings
    static let unavailable = Problem("无法安全写入或核对本机设置。")
    static let stale = Problem("本机设置或所在目录已变化，未覆盖原文件。")
    static let busy = Problem("本机设置正在保存或核对，请稍后重试。")
    private static let suffix = ".lock"
    static let lockName = name(for: file)

    fileprivate static func name(for filename: String) -> String {
        ImportScan.Limits.dot + filename + suffix
    }

    static func acquire(home: URL) throws -> LocalExclusiveLock {
        try LocalArchiveFile<Self>(home: home).acquireSettingsLock()
    }

    static func check(_ lease: LocalExclusiveLock, home: URL) throws {
        try LocalArchiveFile<Self>(home: home).checkSettingsLock(lease)
    }

    static func save(_ data: Data, to url: URL, validate: ((Data?) throws -> Void)? = nil) throws {
        let archive = try LocalArchiveFile<Self>(settingsURL: url)
        let lease = try archive.acquireSettingsLock()
        defer { withExtendedLifetime(lease) {} }
        let baseline = try archive.read()
        try validate?(baseline)
        try archive.replaceLocked(data, replacing: baseline) {
            try archive.checkSettingsLock(lease)
        }
    }
}

/// One private regular file per feature. Keep the directory descriptor pinned for
/// compare-and-replace. A publisher also holds the lock between its two writes.
final class LocalArchiveFile<Settings: LocalArchivePolicy> {
    private typealias Mode = ArchiveMode
    private let directory: Int32
    private let path: String

    private let filename: String

    convenience init(home: URL, record: UUID? = nil) throws {
        try self.init(home: home, filename: record.map { $0.uuidString + Settings.file } ?? Settings.file)
    }

    private init(home: URL, filename: String) throws {
        self.filename = filename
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

    // A multi-file transaction may already hold the home lock. The URL
    // alone cannot establish that reopening it reached the locked directory.
    convenience init(home: URL, matchingLockedDirectory locked: Int32) throws {
        try self.init(home: home)
        var held = stat(), opened = stat()
        guard fstat(locked, &held) == .zero, fstat(directory, &opened) == .zero,
              held.st_dev == opened.st_dev, held.st_ino == opened.st_ino else { throw Settings.stale }
    }

    /// Open a second archive only in the directory protected by this file's lock.
    func siblingLocked<Other: LocalArchivePolicy>(_ policy: Other.Type, home: URL) throws -> LocalArchiveFile<Other> {
        try LocalArchiveFile<Other>(home: home, matchingLockedDirectory: directory)
    }

    // The report fork must share the directory protected by the source lock.
    // Reopening the path here could target a replacement directory.
    private init(pinnedDirectory: Int32, path: String, record: UUID) throws {
        let fd = fcntl(pinnedDirectory, F_DUPFD_CLOEXEC, Int32.zero)
        guard fd >= .zero else { throw Settings.unavailable }
        directory = fd
        self.path = path
        filename = record.uuidString + Settings.file
    }

    func forkLocked(_ data: Data, record: UUID, baseline: Data,
                    validateBeforeRename: (() throws -> Void)? = nil) throws where Settings == ReportPolicy {
        guard owns(directory, in: AT_FDCWD, name: path), try read() == baseline else { throw Settings.stale }
        let copy = try LocalArchiveFile(pinnedDirectory: directory, path: path, record: record)
        guard let validateBeforeRename else { return try copy.replaceLocked(data, replacing: nil) }
        try copy.replaceLocked(data, replacing: nil) {
            try validateBeforeRename()
            // The new draft's destination is absent. Its original must also
            // still match the revision on which the fork was based.
            guard try self.read() == baseline else { throw Settings.stale }
        }
    }

    deinit { close(directory) }

    func read() throws -> Data? { try read(named: filename) }

    private func read(named name: String) throws -> Data? {
        let fd = openat(directory, name, Mode.readOnly)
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
              !Settings.requiresPrivateMode || info.st_mode & Mode.accessBits == Mode.privateFile,
              info.st_uid == geteuid(), info.st_size > 0, info.st_size <= Settings.maxBytes else {
            throw Settings.unavailable
        }
        return Int(info.st_size)
    }

    /// Pin the same private regular file as read(). Before the first save,
    /// watch the already validated directory for creation without writing it.
    /// The source owns its descriptor even after this archive is released.
    func observeChanges(allowMissing: Bool = false, _ notify: @escaping @Sendable () -> Void) throws
        -> DispatchSourceFileSystemObject {
        let opened = openat(directory, filename, Mode.readOnly)
        let fd: Int32
        if opened < .zero {
            guard errno == ENOENT, allowMissing else { throw Settings.unavailable }
            fd = fcntl(directory, F_DUPFD_CLOEXEC, Int32.zero)
            guard fd >= .zero else { throw Settings.unavailable }
        } else {
            do { _ = try checkedSize(opened) }
            catch { close(opened); throw error }
            fd = opened
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: Mode.reportChanges,
                                                               queue: .main)
        source.setCancelHandler { close(fd) }
        source.setEventHandler(handler: notify)
        source.activate()
        guard owns(directory, in: AT_FDCWD, name: path) else {
            source.cancel()
            throw Settings.stale
        }
        return source
    }

    /// Arm first, then check the snapshot. A replacement unlinks the watched
    /// inode, so repeat both steps after every signal. For an absent baseline,
    /// unrelated writes in the directory must not invalidate the snapshot.
    @MainActor
    static func monitor(home: URL, allowMissing: Bool, check: @MainActor () throws -> Void) async throws {
        guard !Task.isCancelled else { return }
        let archive = try Self(home: home)
        while !Task.isCancelled {
            let (events, signal) = AsyncStream<Void>.makeStream()
            let monitor = try archive.observeChanges(allowMissing: allowMissing) { signal.finish() }
            defer { monitor.cancel() }
            try check()
            var iterator = events.makeAsyncIterator()
            _ = await iterator.next()
        }
    }

    private func owns(_ fd: Int32, in parent: Int32, name: String) -> Bool {
        Self.sameFile(fd, in: parent, name: name)
    }

    private static func sameFile(_ fd: Int32, in parent: Int32, name: String) -> Bool {
        var opened = stat(), current = stat()
        return fstat(fd, &opened) == 0 && fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            opened.st_dev == current.st_dev && opened.st_ino == current.st_ino &&
            (opened.st_mode & S_IFMT != S_IFREG || opened.st_nlink == 1)
    }

    func publish(_ data: Data, replacing baseline: Data?, retryDelays: [useconds_t] = []) throws {
        try exclusively(retryDelays: retryDelays) { try replaceLocked(data, replacing: baseline) }
    }

    // Only background draft writes opt into waiting. Never retry a failed
    // comparison or a publication that may have already changed the file.
    func exclusively<T>(retryDelays: [useconds_t] = [], busy: Error = ArchiveMode.busy,
                        _ work: () throws -> T) throws -> T {
        var delays = retryDelays.makeIterator()
        while flock(directory, LOCK_EX | LOCK_NB) != .zero {
            let code = errno
            guard code == EWOULDBLOCK, let delay = delays.next() else {
                Desktop.log.warning("Archive lock unavailable, errno \(code, privacy: .public)")
                guard code == EWOULDBLOCK else { throw Settings.unavailable }
                throw busy
            }
            usleep(delay)
        }
        defer { flock(directory, LOCK_UN) }
        return try work()
    }

    func removeLocked(replacing baseline: Data) throws where Settings == ReportPolicy {
        guard try read() == baseline, owns(directory, in: AT_FDCWD, name: path),
              unlinkat(directory, filename, 0) == 0 else { throw Settings.stale }
    }

    private func writeStage(_ data: Data) throws -> (descriptor: Int32, name: String) {
        guard !data.isEmpty, data.count <= Settings.maxBytes else { throw Settings.unavailable }
        let temp = ImportScan.Limits.dot + UUID().uuidString
        let fd = openat(directory, temp, Mode.staging, Mode.privateFile)
        guard fd >= 0 else { throw Settings.unavailable }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            // A restrictive umask can also remove owner access. Keep the previous
            // snapshot if the new private file would fail our own read policy.
            if Settings.requiresPrivateMode, try checkedSize(fd) != data.count { throw Settings.unavailable }
            return (fd, temp)
        } catch {
            if owns(fd, in: directory, name: temp) { unlinkat(directory, temp, 0) }
            close(fd)
            throw error
        }
    }

    private func installLocked(_ fd: Int32, name: String, replacing baseline: Data?) throws {
        let flags = baseline == nil ? UInt32(RENAME_EXCL) : 0
        guard try read() == baseline, owns(directory, in: AT_FDCWD, name: path),
              owns(fd, in: directory, name: name),
              renameatx_np(directory, name, directory, filename, flags) == 0 else { throw Settings.stale }
    }

    func replaceLocked(_ data: Data, replacing baseline: Data?,
                       validateBeforeRename: (() throws -> Void)? = nil) throws {
        let (fd, name) = try writeStage(data)
        defer { close(fd) }
        do {
            try validateBeforeRename?()
            try installLocked(fd, name: name, replacing: baseline)
        } catch {
            if owns(fd, in: directory, name: name) { unlinkat(directory, name, 0) }
            throw error
        }
    }

    private func validLockFile(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == .zero && info.st_mode & S_IFMT == S_IFREG &&
            info.st_uid == geteuid() && info.st_nlink == 1 && info.st_size == .zero &&
            info.st_mode & (S_IRWXG | S_IRWXO) == .zero
    }

    private func acquireFileLock(named name: String, busy: Problem, log: Logger) throws -> LocalExclusiveLock {
        guard owns(directory, in: AT_FDCWD, name: path) else { throw Settings.unavailable }
        let fd = openat(directory, name, Mode.lock, Mode.privateFile)
        guard fd >= .zero else { throw Settings.unavailable }
        guard validLockFile(fd) else {
            close(fd)
            throw Settings.unavailable
        }
        let lock = try LocalExclusiveLock(taking: fd, busy: busy, unavailable: Settings.unavailable, log: log)
        guard validLockFile(fd), owns(directory, in: AT_FDCWD, name: path),
              owns(fd, in: directory, name: name) else { throw Settings.unavailable }
        return lock
    }
}

extension LocalArchiveFile {
    struct DirectoryID: Sendable, Equatable {
        let device: dev_t
        let inode: ino_t
    }

    func directoryID() throws -> DirectoryID {
        var info = stat()
        guard fstat(directory, &info) == .zero else { throw Settings.unavailable }
        return DirectoryID(device: info.st_dev, inode: info.st_ino)
    }
}

extension LocalArchiveFile where Settings == PlanArchivePolicy {
    /// Only a private, synchronized temporary file crosses the actor boundary.
    /// No directory lock is held during encoding, writing, or cancellation.
    final class StagedPlan: Sendable {
        fileprivate let parent: Int32
        fileprivate let descriptor: Int32
        fileprivate let name: String
        let bytes: Data

        fileprivate init(file: LocalArchiveFile, bytes: Data) throws {
            let parent = fcntl(file.directory, F_DUPFD_CLOEXEC, Int32.zero)
            guard parent >= .zero else { throw Settings.unavailable }
            do {
                (descriptor, name) = try file.writeStage(bytes)
            } catch {
                close(parent)
                throw error
            }
            self.parent = parent
            self.bytes = bytes
        }

        deinit {
            // On success the temporary name is gone. Never remove a replacement.
            if LocalArchiveFile.sameFile(descriptor, in: parent, name: name) {
                unlinkat(parent, name, .zero)
            }
            close(descriptor)
            close(parent)
        }
    }

    func stagePlan(_ data: Data) throws -> StagedPlan {
        try StagedPlan(file: self, bytes: data)
    }

    func installPlanLocked(_ stage: StagedPlan, replacing baseline: Data?) throws {
        // The staging interval includes a suspension. Compare exact bytes as
        // well as both pinned identities, even on the first save.
        guard owns(stage.parent, in: AT_FDCWD, name: path),
              owns(stage.descriptor, in: directory, name: stage.name),
              try read(named: stage.name) == stage.bytes else { throw Settings.stale }
        try installLocked(stage.descriptor, name: stage.name, replacing: baseline)
    }
}

extension LocalArchiveFile where Settings == CalendarSyncStore.Rule {
    func calendarDirectoryID() throws -> DirectoryID {
        guard owns(directory, in: AT_FDCWD, name: path) else { throw Settings.stale }
        return try directoryID()
    }

    // Keep the stable sibling locked across EventKit work. The workspace
    // directory lock remains free for short, atomic saves inside the operation.
    func withCalendarLease<T>(_ body: () throws -> T) throws -> T {
        let name = SettingsWriteLease.name(for: filename)
        let lock = try acquireFileLock(named: name, busy: Settings.busy, log: Settings.log)
        defer { withExtendedLifetime(lock) {} }
        let result = try body()
        guard validLockFile(lock.descriptor), owns(directory, in: AT_FDCWD, name: path),
              owns(lock.descriptor, in: directory, name: name) else { throw Settings.stale }
        return result
    }
}

extension LocalArchiveFile where Settings == OmniWriteCheckpoint.Policy {
    func omniDirectoryID() throws -> DirectoryID { try directoryID() }

    func acquireOmniWriteLock() throws -> LocalExclusiveLock {
        try acquireFileLock(named: Settings.lockName, busy: Settings.concurrent, log: OmniWritePolicy.log)
    }

    func checkOmniWriteLock(_ descriptor: Int32) throws {
        guard validLockFile(descriptor), owns(directory, in: AT_FDCWD, name: path),
              owns(descriptor, in: directory, name: Settings.lockName) else { throw Settings.unavailable }
    }
}

extension LocalArchiveFile where Settings == SettingsWriteLease {
    /// A standalone settings file can use another name alongside unrelated
    /// settings in the same directory. Only a single path component is valid.
    fileprivate convenience init(settingsURL url: URL) throws {
        typealias Limits = ImportScan.Limits
        let name = url.lastPathComponent, home = url.deletingLastPathComponent()
        guard url.isFileURL, !url.hasDirectoryPath, !name.isEmpty,
              name != Limits.dot, name != Limits.parent, !name.contains(Limits.root),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              Settings.name(for: name).utf8.count <= Int(NAME_MAX),
              url.path.utf8.elementsEqual(home.appending(path: name).path.utf8)
        else { throw Settings.unavailable }
        try self.init(home: home, filename: name)
    }

    fileprivate func acquireSettingsLock() throws -> LocalExclusiveLock {
        try acquireFileLock(named: Settings.name(for: filename), busy: Settings.busy, log: Desktop.log)
    }

    fileprivate func checkSettingsLock(_ lock: LocalExclusiveLock) throws {
        guard validLockFile(lock.descriptor), owns(directory, in: AT_FDCWD, name: path),
              owns(lock.descriptor, in: directory, name: Settings.name(for: filename)) else {
            throw Settings.stale
        }
    }
}
