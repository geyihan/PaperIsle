import Darwin
import Foundation
import IsleCore

/// Borrow the locked library descriptor until the manifest has committed. Keep
/// inode identities, not one open descriptor per article or folder.
final class WikiFileTransaction {
    private typealias Identity = LibraryFiles.Identity
    private enum Mode {
        static let directory = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        static let read = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        static let create = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
        static let folderPermissions = mode_t(S_IRWXU)
        static let filePermissions = mode_t(S_IRUSR | S_IWUSR)
        static let separator = "/"
        static let slash = UInt8(ascii: "/")
        static let dot = UInt8(ascii: ".")
        static let recoveryPrefix = ".paperisle-swap-"
        static var stagingName: String { "." + UUID().uuidString }
        static let forbidden = CharacterSet.controlCharacters.union(.init(charactersIn: "\\:"))
        static let occupied = Problem("目标已存在或无法写入，未覆盖已有内容。")
    }

    // A process exit after a swap but before manifest publication cannot run
    // deinit. Derive a bounded recovery name from both versions and the target.
    static func recoveryName(_ path: String, previous: String, installed: String) -> String {
        let key = path.precomposedStringWithCanonicalMapping + previous + installed
        return Mode.recoveryPrefix + LibraryFormat.sha(Data(key.utf8))
    }

    private struct Path {
        let parent: String
        let name: String
        let limit: Int
        let markdown: Bool

        init(_ raw: String, folder: Bool = false, native: Bool = false) throws {
            if native, raw == Policy.manifest {
                name = raw
                parent = ""
                markdown = false
                limit = Policy.maxRecord
                return
            }
            var parts = try components(raw, native: native)
            guard parts.count > 1 else { throw LibraryFormat.invalid }
            name = parts.removeLast()
            parent = parts.joined(separator: Mode.separator)
            let suffix = (name as NSString).pathExtension.lowercased()
            markdown = suffix == LibraryFormat.markdownExtension
            let system = native && (name == MarkdownPolicy.anchor || parent == MarkdownPolicy.metadata)
            guard folder || system || markdown || AttachmentFormat.kind(ext: suffix) == .image
            else { throw LibraryFormat.invalid }
            limit = system ? Policy.maxRecord : AttachmentFormat.byteLimit(ext: suffix)
        }
    }

    private struct File {
        let id: Identity
        let digest: String
        let birth: timespec?
    }
    private struct Write {
        let path: Path
        let installed: File
        let temporary: String
        let previous: File?
    }

    private let rootFD: Int32
    private let root: Identity
    private var folders: [String: Identity] = [:]
    private var folderKeys = Set<String>()
    private var created: [String] = []
    private var preserved: [(path: Path, file: File)] = []
    private var writes: [Write] = []
    private var withdrawals = [(target: Path, original: File, temporary: String)]()
    private var retiringFolders = Set<String>()
    private var destinations = Set<String>()
    private var committed = false

    /// Only the exact rollback copies owned and verified by this transaction
    /// may be omitted when reopening a staged identity change.
    var rollbackPaths: Set<String> {
        func relative(_ path: Path, _ temporary: String) -> String {
            path.parent.isEmpty ? temporary : path.parent + Mode.separator + temporary
        }
        return Set(writes.compactMap { item in
            item.previous == nil ? nil : relative(item.path, item.temporary)
        }).union(withdrawals.map { relative($0.target, $0.temporary) })
    }

    private let native: Bool

    init(rootFD: Int32, native: Bool = false) throws {
        self.native = native
        self.rootFD = rootFD
        root = try .file(rootFD)
        try withFolder(LibraryFormat.wiki) { _ in }
    }

    deinit {
        guard !committed else { return }
        for prior in withdrawals.reversed() { settle(prior.target, prior.original, prior.temporary) }
        for write in writes.reversed() { cleanUp(write) }
        for path in created.reversed() { removeEmptyFolder(path) }
    }

    private static func components(_ path: String, native: Bool) throws -> [String] {
        guard path.utf8.count < Int(PATH_MAX) else { throw LibraryFormat.invalid }
        // Split on POSIX bytes even if a combining mark follows a slash.
        let parts = path.utf8.split(separator: Mode.slash, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        if native, parts.first == MarkdownPolicy.metadata {
            guard parts.count == 1 || (parts.count == 2 && MarkdownPolicy.recordID(parts[1]) != nil)
            else { throw LibraryFormat.invalid }
            return parts
        }
        let dirs = native && parts.last == MarkdownPolicy.anchor ? parts.dropLast() : parts[...]
        guard dirs.first == LibraryFormat.wiki, dirs.allSatisfy({
            !$0.isEmpty && $0.utf8.count <= Int(NAME_MAX) && $0 == $0.clean &&
            $0.utf8.first != Mode.dot && $0.rangeOfCharacter(from: Mode.forbidden) == nil
        }) else { throw LibraryFormat.invalid }
        return parts
    }

    /// Reopen each ancestor without traversing links. Once seen, a component
    /// may neither disappear and be recreated nor change volume or inode.
    private func withFolder<T>(_ path: String, create: Bool = false, _ body: (Int32) throws -> T) throws -> T {
        if native && path.isEmpty { return try body(rootFD) }
        var fd = rootFD
        defer { if fd != rootFD { close(fd) } }
        var prefix = ""
        for name in try Self.components(path, native: native) {
            prefix = prefix.isEmpty ? name : prefix + Mode.separator + name
            let known = folders[prefix]
            if known == nil, folderKeys.contains(Organization.key(prefix)) { throw LibraryFormat.invalid }
            var child = openat(fd, name, Mode.directory)
            var made = false
            if child < 0, errno == ENOENT, create, known == nil,
               fd != rootFD || (native && name == MarkdownPolicy.metadata) {
                guard mkdirat(fd, name, Mode.folderPermissions) == 0 else { throw Mode.occupied }
                made = true
                child = openat(fd, name, Mode.directory)
            }
            guard child >= 0 else { throw LibraryFormat.changed }
            let parent = fd
            fd = child
            defer { if parent != rootFD { close(parent) } }
            let identity = try Identity.file(fd)
            guard identity.volume == root.volume, identity.matches(parent, name: name),
                  known == nil || known == identity else { throw LibraryFormat.changed }
            if known == nil {
                folders[prefix] = identity
                folderKeys.insert(Organization.key(prefix))
            }
            if made { created.append(prefix) }
        }
        return try body(fd)
    }

    func ensureDirectory(_ path: String) throws {
        guard !committed else { throw LibraryFormat.invalid }
        try Task.checkCancellation()
        try withFolder(path, create: true) { _ in }
    }

    /// Leaving an old folder without its anchor would cause an unconfirmed
    /// identity on the next scan. Bind the old directories before staging.
    func prepareFolderRemoval(_ paths: Set<String>, withdrawing files: Set<String>) throws {
        guard native, !committed, writes.isEmpty, withdrawals.isEmpty, retiringFolders.isEmpty else {
            throw LibraryFormat.invalid
        }
        retiringFolders = paths
        try checkFolderRemoval(allowing: files)
    }

    private func checkFolderRemoval(allowing files: Set<String>) throws {
        var allowed = retiringFolders.union(files)
        for path in retiringFolders {
            try Task.checkCancellation()
            try withFolder(path) { parent in
                try MarkdownDisk.visitNames(in: parent) { name in
                    guard allowed.remove(path + Mode.separator + name) != nil else {
                        Policy.logger.warning("Refused Markdown folder removal with untracked entries")
                        throw MarkdownDisk.Rule.unmanagedContent
                    }
                }
            }
        }
    }

    /// Return only a regular, single-link file that still names the bytes read.
    private func checked(_ parent: Int32, _ name: String, target: Path, digest: String) throws -> File {
        guard LibraryFormat.validDigest(digest) else { throw LibraryFormat.invalid }
        let fd = openat(parent, name, Mode.read)
        guard fd >= 0 else { throw LibraryFormat.changed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS) == .zero,
              info.st_dev == root.volume, info.st_size >= 0, info.st_size <= target.limit,
              info.st_size > 0 || target.markdown else { throw LibraryFormat.changed }
        let size = Int(info.st_size), identity = Identity(info)
        let modified = info.st_mtimespec
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try file.read(upToCount: size + 1) ?? Data()
        guard bytes.count == size, LibraryFormat.sha(bytes) == digest,
              fstat(fd, &info) == 0, info.st_nlink == 1, info.st_size == size,
              modified.tv_sec == info.st_mtimespec.tv_sec, modified.tv_nsec == info.st_mtimespec.tv_nsec,
              identity.matches(parent, name: name) else { throw LibraryFormat.changed }
        return File(id: identity, digest: digest, birth: info.st_birthtimespec)
    }

    func preserve(_ path: String, digest: String) throws {
        try Task.checkCancellation()
        let target = try Path(path, native: native)
        let key = Organization.key(path)
        guard !committed, !destinations.contains(key), LibraryFormat.validDigest(digest) else { throw LibraryFormat.invalid }
        let file = try withFolder(target.parent) { parent in
            try checked(parent, target.name, target: target, digest: digest)
        }
        preserved.append((target, file))
        destinations.insert(key)
    }

    func write(_ data: Data, to path: String, replacing expectedDigest: String? = nil) throws {
        try Task.checkCancellation()
        let target = try Path(path, native: native)
        let key = Organization.key(path)
        guard !committed, !destinations.contains(key), data.count <= target.limit,
              !data.isEmpty || target.markdown,
              expectedDigest.map(LibraryFormat.validDigest) ?? true else { throw LibraryFormat.invalid }
        try withFolder(target.parent, create: expectedDigest == nil) { parent in
            let prior = try expectedDigest.map { try checked(parent, target.name, target: target, digest: $0) }
            let digest = LibraryFormat.sha(data)
            let temporary = expectedDigest.map { Self.recoveryName(path, previous: $0, installed: digest) }
                ?? Mode.stagingName
            let fd = openat(parent, temporary, Mode.create, Mode.filePermissions)
            guard fd >= 0 else { throw Mode.occupied }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let staged = File(id: try .file(fd), digest: digest, birth: nil)
            var pending = true
            defer {
                if pending, staged.id.matches(parent, name: temporary), unlinkat(parent, temporary, 0) != 0 {
                    Policy.logger.warning("Wiki staging file retained")
                }
            }
            try file.write(contentsOf: data)
            try file.synchronize()
            try file.close()

            // Swapping, instead of overwriting, keeps the old inode available
            // for rollback until the caller has published the new manifest.
            let flags = UInt32(prior == nil ? RENAME_EXCL : RENAME_SWAP)
            guard staged.id.matches(parent, name: temporary), prior?.id.matches(parent, name: target.name) != false,
                  renameatx_np(parent, temporary, parent, target.name, flags) == 0 else { throw Mode.occupied }
            pending = false
            let change = Write(path: target, installed: staged, temporary: temporary, previous: prior)
            writes.append(change)
            destinations.insert(key)
            guard staged.id.matches(parent, name: target.name), prior?.id.matches(parent, name: temporary) != false
            else { throw LibraryFormat.changed }
        }
    }

    private func check(_ file: File, in parent: Int32, name: String, target: Path) throws {
        guard try checked(parent, name, target: target, digest: file.digest).id == file.id else {
            throw LibraryFormat.changed
        }
    }

    /// An open editor can keep writing the original inode after the name swap.
    /// Restore that inode on abort, but never delete it or accept a replacement
    /// on identity alone. The destination must still be ours or absent.
    private func checkOriginal(_ file: File, in parent: Int32, name: String, target: Path) throws {
        do {
            try check(file, in: parent, name: name, target: target)
        } catch {
            var info = stat()
            guard native, !committed, let birth = file.birth,
                  fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == .zero,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  Identity(info) == file.id, info.st_birthtimespec.tv_sec == birth.tv_sec,
                  info.st_birthtimespec.tv_nsec == birth.tv_nsec else { throw error }
            Policy.logger.warning("Restoring original Markdown file modified during transaction")
        }
    }

    /// A native library has no authoritative file list. Stage removals too,
    /// otherwise a failed move could leave two visible copies with the same ID.
    func withdraw(_ path: String, digest: String) throws {
        let target = try Path(path, native: native)
        guard native, !committed, !destinations.contains(Organization.key(path)) else { throw LibraryFormat.invalid }
        try withFolder(target.parent) { parent in
            let current = try checked(parent, target.name, target: target, digest: digest)
            let temporary = Mode.recoveryPrefix + UUID().uuidString
            guard current.id.matches(parent, name: target.name),
                  renameatx_np(parent, target.name, parent, temporary, UInt32(RENAME_EXCL)) == 0
            else { throw LibraryFormat.changed }
            withdrawals.append((target, current, temporary))
        }
    }

    private func settle(_ target: Path, _ prior: File, _ temporary: String) {
        do {
            try withFolder(target.parent) { parent in
                try checkOriginal(prior, in: parent, name: temporary, target: target)
                let code = committed ? unlinkat(parent, temporary, 0)
                    : renameatx_np(parent, temporary, parent, target.name, UInt32(RENAME_EXCL))
                guard code == 0 else { throw LibraryFormat.changed }
            }
        } catch { Policy.logger.warning("Retained Markdown recovery copy after concurrent change") }
    }

    func verify() throws {
        guard !committed else { throw LibraryFormat.invalid }
        for path in folders.keys {
            try Task.checkCancellation()
            try withFolder(path) { _ in }
        }
        for (path, file, temporary) in withdrawals {
            try withFolder(path.parent) { parent in
                try check(file, in: parent, name: temporary, target: path)
            }
        }
        for (path, file) in preserved {
            try Task.checkCancellation()
            try withFolder(path.parent) { parent in
                try check(file, in: parent, name: path.name, target: path)
            }
        }
        for write in writes {
            try Task.checkCancellation()
            try withFolder(write.path.parent) { parent in
                try check(write.installed, in: parent, name: write.path.name, target: write.path)
                if let prior = write.previous {
                    try check(prior, in: parent, name: write.temporary, target: write.path)
                }
            }
        }
        // Any file added since the preflight vetoes the commit while rollback
        // is still possible. Only the verified withdrawal copies can remain.
        if !retiringFolders.isEmpty {
            try checkFolderRemoval(allowing: Set(withdrawals.map { $0.target.parent + Mode.separator + $0.temporary }))
        }
    }

    /// Never roll back a published manifest. Cleanup is best effort and must
    /// leave changed files, untracked siblings and nonempty folders intact.
    func finish(removing files: [String: String], directories: Set<String>) {
        guard !committed else { return }
        committed = true
        let retained = folderKeys
        for prior in withdrawals { settle(prior.target, prior.original, prior.temporary) }
        for write in writes where write.previous != nil { cleanUp(write) }
        for (path, digest) in files {
            do {
                let file = try Path(path, native: native)
                guard !destinations.contains(Organization.key(path)) else { continue }
                try withFolder(file.parent) { parent in
                    _ = try checked(parent, file.name, target: file, digest: digest)
                    guard unlinkat(parent, file.name, 0) == 0 else { throw LibraryFormat.changed }
                }
            } catch { Policy.logger.warning("Obsolete Wiki file retained") }
        }
        for path in directories.sorted(by: { $0.utf8.count > $1.utf8.count })
            where native || !retained.contains(Organization.key(path)) { removeEmptyFolder(path) }
    }

    private func cleanUp(_ write: Write) {
        do {
            try withFolder(write.path.parent) { parent in
                let path = write.path
                if let prior = write.previous {
                    try checkOriginal(prior, in: parent, name: write.temporary, target: path)
                }
                if !committed {
                    try check(write.installed, in: parent, name: path.name, target: path)
                    if write.previous != nil {
                        guard renameatx_np(parent, write.temporary, parent, path.name, UInt32(RENAME_SWAP)) == 0
                        else { throw LibraryFormat.changed }
                    }
                }
                let name = write.previous == nil ? path.name : write.temporary
                let discard = committed ? write.previous : write.installed
                guard discard?.id.matches(parent, name: name) == true, unlinkat(parent, name, 0) == 0
                else { throw LibraryFormat.changed }
            }
        } catch { Policy.logger.warning("Wiki transaction retained files after external change or I/O failure") }
    }

    private func removeEmptyFolder(_ path: String) {
        do {
            if native && path == MarkdownPolicy.metadata {
                if let known = folders[path], known.matches(rootFD, name: path) { _ = unlinkat(rootFD, path, AT_REMOVEDIR) }
                return
            }
            let directory = try Path(path, folder: true, native: native)
            try withFolder(directory.parent) { parent in
                if let known = folders[path], !known.matches(parent, name: directory.name) { throw LibraryFormat.changed }
                guard unlinkat(parent, directory.name, AT_REMOVEDIR) == 0 || errno == ENOTEMPTY || errno == ENOENT
                else { throw LibraryFormat.changed }
            }
        } catch { Policy.logger.warning("Obsolete Wiki directory retained") }
    }
}
