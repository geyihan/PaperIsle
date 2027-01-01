import CRemoveFile
import Darwin
import Foundation
import OSLog
import IsleCore

/// The preview owns no file descriptors. Publication must re-open the same
/// directory and check the free space again before creating any staging files.
package struct BackupDestination: Sendable {
    private typealias Identity = LibraryFiles.Identity

    private enum PolicyValues {
        static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        static let permissions = mode_t(S_IRWXU)
        static let here = ".", up = "..", slash = "/", local = "localhost"
        static let protectedFiles = [Policy.manifest, BackupRecord.metadataName]
        static let aliases = ["/tmp", "/var", "/etc"]
        static let privateRoot = "/private"
        static let stagingPrefix = ".paperisle-backup-"
        static let metadataBytes = Policy.mebibyte
        static let maxPayload = Policy.maxLibrary + Policy.maxManifest + metadataBytes
            + WikiLayout.maxBytes + Policy.maxLibrary
        static let maxFiles = Policy.maxTopics * (Policy.maxFiles + 1) + 2 + WikiLayout.maxFiles + Policy.maxTopics
        static let reserveBytes = Int64(8 * Policy.mebibyte)
        static let allocationFloor: UInt32 = 4 * 1024
        static let rollbackFlags = UInt32(REMOVEFILE_RECURSIVE | REMOVEFILE_KEEP_PARENT)
        static let invalid = Problem("请选择有效的本机文件夹，路径不可包含符号链接。")
        static let unavailable = Problem("备份或恢复目录无法访问，请确认已连接本机磁盘且所选文件夹存在。")
        static let permission = Problem("目标文件夹不可写，请选择其他位置。")
        static let changed = Problem("目标文件夹在操作期间发生变化，请重新选择。")
        static let occupied = Problem("目标名称已存在，不能覆盖已有文件或目录。")
        static let nested = Problem("目标文件夹位于知识库或备份内，请选择其他位置。")
        static let invalidSize = Problem("备份大小或文件数量超出可处理范围。")
        static let noCapacity = Problem("无法确认目标磁盘的可用空间。")
        static let failed = Problem("无法安全写入新目录，请检查权限及磁盘空间。")
        static let log = Logger(subsystem: Policy.subsystem, category: "backup-destination")
    }
    private typealias Limits = PolicyValues

    package let url: URL
    package let availableBytes: Int64
    package let requiredBytes: Int64
    private let parentID: Identity
    private let roots: [URL]

    /// Pass the source and any other mounted directories that must never
    /// receive a backup. Each must be reachable, but may be on another volume.
    /// Duplicates are allowed when the source is itself a mounted directory.
    package init(at url: URL, outside roots: [URL], payloadBytes: Int, fileCount: Int) throws {
        try Task.checkCancellation()
        guard payloadBytes > 0, payloadBytes <= Limits.maxPayload,
              fileCount > 0, fileCount <= Limits.maxFiles else { throw Limits.invalidSize }
        guard !roots.isEmpty, roots.count <= Policy.maxTopics else { throw Limits.invalid }
        _ = try Self.directPath(url)
        let name = url.lastPathComponent
        guard !name.isEmpty, name == name.clean, name.utf8.count <= Int(NAME_MAX) else { throw Limits.invalid }
        let parentURL = url.deletingLastPathComponent()
        let parent = try Self.openDirectory(parentURL)
        defer { close(parent) }
        try Self.checkTarget(url, outside: roots, parent: parent)
        let volume = try Self.volume(parent)
        let bytes = Int64(payloadBytes)
        // Small files can each consume their own allocation unit. Keep a
        // separate reserve for directories and filesystem metadata.
        let block = max(volume.f_bsize, Limits.allocationFloor)
        let required = bytes + Int64(fileCount) * Int64(block) + Limits.reserveBytes
        let available = try Self.available(on: volume)
        try Self.requireSpace(available: available, required: required)
        self.url = url
        self.roots = roots
        availableBytes = available
        requiredBytes = required
        parentID = try Identity.file(parent)
    }

    private static func directPath(_ url: URL) throws -> String {
        let path = url.path
        // URL.path silently escapes encoded NULs and slashes. Reject any
        // difference between the decoded URL and its filesystem interpretation.
        let decoded = url.path(percentEncoded: false)
        guard url.isFileURL, url.baseURL == nil, path.hasPrefix(Limits.slash), path != Limits.slash,
              path.utf8.count < Int(PATH_MAX), decoded == path || decoded == path + Limits.slash,
              url.host?.isEmpty != false || url.host == Limits.local,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !url.pathComponents.contains(Limits.here), !url.pathComponents.contains(Limits.up) else {
            throw Limits.invalid
        }
        let systemPath = Limits.aliases.contains { path == $0 || path.hasPrefix($0 + Limits.slash) }
        let direct = systemPath ? Limits.privateRoot + path : path
        guard direct.utf8.count < Int(PATH_MAX) else { throw Limits.invalid }
        return direct
    }

    private static func volume(_ fd: Int32) throws -> statfs {
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw Limits.unavailable
        }
        return volume
    }

    /// The caller owns the returned descriptor and must close it.
    package static func openDirectory(_ url: URL) throws -> Int32 {
        let fd = open(try directPath(url), Limits.directoryFlags)
        guard fd >= 0 else { throw Limits.invalid }
        do {
            _ = try volume(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    package static func validateDirectory(_ url: URL) throws {
        close(try openDirectory(url))
    }

    private static func available(on volume: statfs) throws -> Int64 {
        guard volume.f_bsize > 0 else { throw Limits.noCapacity }
        let (bytes, overflow) = volume.f_bavail.multipliedReportingOverflow(by: UInt64(volume.f_bsize))
        guard !overflow else { throw Limits.noCapacity }
        return Int64(clamping: bytes)
    }

    static func requireSpace(available: Int64, required: Int64) throws {
        guard required > 0, available >= 0 else { throw Limits.noCapacity }
        guard available >= required else {
            let need = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
            let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            throw Problem("目标磁盘空间不足，至少需要 \(need)，当前可用 \(free)。")
        }
    }

    /// A library need not be mounted in this session. Inspect the destination
    /// volume itself, including its root, without following marker symlinks.
    private static func checkAncestors(_ parent: Int32) throws {
        var fd = openat(parent, Limits.here, Limits.directoryFlags)
        guard fd >= 0 else { throw Limits.unavailable }
        defer { close(fd) }
        var current = try Identity.file(fd)
        for _ in 0..<Int(PATH_MAX) {
            try Task.checkCancellation()
            for marker in Limits.protectedFiles {
                var info = stat()
                guard fstatat(fd, marker, &info, AT_SYMLINK_NOFOLLOW) != 0 else { throw Limits.nested }
                guard errno == ENOENT else { throw Limits.unavailable }
            }
            let next = openat(fd, Limits.up, Limits.directoryFlags)
            guard next >= 0 else { throw Limits.unavailable }
            close(fd)
            fd = next
            let ancestor = try Identity.file(fd)
            if ancestor == current || ancestor.volume != current.volume { return }
            current = ancestor
        }
        throw Limits.invalid
    }

    private static func checkTarget(_ url: URL, outside roots: [URL], parent: Int32) throws {
        var info = stat()
        guard fstatat(parent, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) != 0 else { throw Limits.occupied }
        guard errno == ENOENT else { throw Limits.unavailable }
        guard faccessat(parent, Limits.here, W_OK | X_OK, 0) == 0 else { throw Limits.permission }
        try checkAncestors(parent)
        for root in roots {
            try Task.checkCancellation()
            // getRelationship accepts a regular file as its directory argument.
            // Validate the type separately, without imposing MNT_LOCAL on exclusions.
            guard stat(try directPath(root), &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw Limits.unavailable
            }
            try LibraryFiles.requireSeparateDestination(url, outside: root)
        }
    }

    private func checkedParent(checkSpace: Bool) throws -> Int32 {
        try Task.checkCancellation()
        let parent = try Self.openDirectory(url.deletingLastPathComponent())
        do {
            guard try Identity.file(parent) == parentID else { throw Limits.changed }
            try Self.checkTarget(url, outside: roots, parent: parent)
            if checkSpace {
                let available = try Self.available(on: Self.volume(parent))
                try Self.requireSpace(available: available, required: requiredBytes)
            }
            return parent
        } catch {
            close(parent)
            throw error
        }
    }

    package func revalidate() throws {
        close(try checkedParent(checkSpace: true))
    }

    /// Re-estimating a backup can take time. Do not silently accept a new
    /// parent at the same path while the library is being read again.
    func verifySameLocation(as other: BackupDestination) throws {
        guard url == other.url, parentID == other.parentID else { throw Limits.changed }
    }

    /// Build and verify a complete sibling before making the final name visible.
    /// The writer receives an existing, empty private directory on this volume.
    func publish(_ writer: (URL) throws -> Void) throws {
        let token = UUID().uuidString
        Limits.log.info("Backup staging started \(token, privacy: .public)")
        do {
            try stage(name: Limits.stagingPrefix + token, writer: writer)
            Limits.log.info("Backup directory published \(token, privacy: .public)")
        } catch {
            Limits.log.error("Backup publication stopped \(token, privacy: .public)")
            throw error
        }
    }

    /// Do not claim or recursively clean a pre-populated replacement that
    /// appeared between mkdirat and openat. Inspect only the pinned directory.
    private static func requireEmpty(_ fd: Int32) throws {
        let copy = openat(fd, Limits.here, Limits.directoryFlags)
        guard copy >= 0 else { throw Limits.unavailable }
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw Limits.unavailable
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let row = readdir(stream) else {
                guard errno == 0 else { throw Limits.unavailable }
                return
            }
            let length = Int(row.pointee.d_namlen)
            let name = withUnsafeBytes(of: &row.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            guard name == Limits.here || name == Limits.up else { throw Limits.changed }
        }
    }

    private func stage(name: String, writer: (URL) throws -> Void) throws {
        let parent = try checkedParent(checkSpace: true)
        defer { close(parent) }
        let staging = url.deletingLastPathComponent().appending(path: name, directoryHint: .isDirectory)
        _ = try Self.directPath(staging)
        guard mkdirat(parent, name, Limits.permissions) == 0 else { throw Limits.failed }
        let child = openat(parent, name, Limits.directoryFlags)
        guard child >= 0 else { throw Limits.changed }
        defer { close(child) }
        let owned = try Identity.file(child)
        try Self.requireEmpty(child)
        var committed = false
        defer {
            if !committed, owned.matches(parent, name: name) {
                // Empty only the open directory itself. Do not follow symlinks
                // or recursively remove an entry that took over the staging name.
                if removefileat(child, Limits.here, nil, Limits.rollbackFlags) != 0 ||
                    !owned.matches(parent, name: name) ||
                    unlinkat(parent, name, AT_REMOVEDIR) != 0 {
                    Limits.log.warning("A private backup staging directory may remain")
                }
            }
        }
        let pathCheck = try Self.openDirectory(staging)
        defer { close(pathCheck) }
        guard try Identity.file(pathCheck) == owned else { throw Limits.changed }
        try Task.checkCancellation()
        try writer(staging)
        // Payload bytes are already allocated. Requiring them again would
        // reject a valid write on a nearly full volume.
        let finalParent = try checkedParent(checkSpace: false)
        defer { close(finalParent) }
        guard owned.matches(parent, name: name) else { throw Limits.changed }
        try Task.checkCancellation()
        guard renameatx_np(parent, name, finalParent, url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Limits.occupied : Limits.failed
        }
        committed = true
    }
}
