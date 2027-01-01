import Darwin
import Foundation
import IsleCore

/// Open every entry relative to a locked root. Only generated, relative paths enter these methods.
/// O_NOFOLLOW_ANY also rejects links in intermediate directories such as Wiki or Sources.
final class LibraryFiles {
    private enum Mode {
        static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        static let directory = directoryFlags | O_NOFOLLOW
        static let directDirectory = directoryFlags | O_NOFOLLOW_ANY
        static let read = O_RDONLY | O_CLOEXEC | O_NONBLOCK
        static let create = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
        static let filePermissions = mode_t(S_IRUSR | S_IWUSR)
        static let directoryPermissions = mode_t(S_IRWXU)
        static let finderMetadata = ".DS_Store"
        static let currentEntry = ".", parentEntry = ".."
        static let recover = Problem("检测到上次保存中断。已保留两份内容，请将知识库备份并恢复到独立目录后再编辑。")
        static let directoryUnreadable = Problem("无法检查目标目录，请确认读取权限。")
        static let systemAliases = ["/tmp/", "/var/", "/etc/"]
        static let privateRoot = "/private"
    }

    struct Identity: Equatable, Sendable {
        let volume: dev_t
        let inode: ino_t

        init(_ info: stat) {
            volume = info.st_dev
            inode = info.st_ino
        }

        static func file(_ fd: Int32) throws -> Self {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw LibraryFormat.changed }
            return Self(info)
        }

        func matches(_ parent: Int32, name: String) -> Bool {
            var now = stat()
            return fstatat(parent, name, &now, AT_SYMLINK_NOFOLLOW) == 0 && self == Self(now)
        }
    }

    private struct Pending {
        let parent: Int32
        var name: String
        let flags: Int32
        let identity: Identity
        var visible: stat?
        var originalDigest: String?

        /// After publication under a stable name, another writer may modify
        /// the same inode. Never unlink changed bytes on a later abort.
        private func verifyVisible(_ stamp: stat) throws {
            func check() throws {
                var current = stat()
                guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW_ANY) == .zero else {
                    throw LibraryFormat.changed
                }
                try MarkdownDisk.check(current, against: stamp)
            }
            try check()
            if let originalDigest {
                guard stamp.st_size > .zero, stamp.st_size <= Policy.maxBytes,
                      stamp.st_flags & UInt32(SF_DATALESS) == .zero else { throw LibraryFormat.changed }
                let fd = openat(parent, name, Mode.read | O_NOFOLLOW_ANY)
                let data = try LibraryFiles.data(fd: fd, limit: Int(stamp.st_size), internalFile: true)
                guard LibraryFormat.sha(data) == originalDigest else { throw LibraryFormat.changed }
                try check()
            }
        }

        func discardIfOwned() {
            if let visible {
                do { try verifyVisible(visible) } catch {
                    Policy.logger.warning("Retained externally changed file during library rollback")
                    return
                }
            }
            if identity.matches(parent, name: name), unlinkat(parent, name, flags) != 0 {
                Policy.logger.warning("Incomplete rollback, unreferenced files may remain")
            }
        }
    }

    private let rootFD: Int32
    private let rootPath: String
    private let writing: Bool
    private(set) var layout: WikiLayout?
    private var pages = [String: LibraryFormat.Page]()
    private var visible = [String: String]()
    private var imageDirectories = Set<String>()
    private(set) var interrupted = false
    var recoveryReason: String? { interrupted ? Mode.recover.message : nil }
    private var visibleBytes = 0
    private(set) var markdown: MarkdownVolume?
    private var grant: MCPAccess.Grant?
    private(set) var committedMarkdown = false
    private var reservedOriginals = Set<String>()
    private var transactionFiles = Set<String>()
    private var ownsLock = false
    private var pending: [Pending] = []
    private var directories: [String: Int32] = [:]

    convenience init(_ root: URL, writing: Bool = false, fresh: Bool = false) throws {
        try self.init(root, writing: writing, fresh: fresh, publishing: false, expected: nil)
    }

    /// A publication always addresses an existing directory. A preview takes a
    /// shared lock only; a commit must still see the exact directory inspected.
    convenience init(publication root: URL, empty: Bool = false, updating expected: Identity? = nil) throws {
        try self.init(root, writing: expected != nil, fresh: empty, publishing: true, expected: expected)
    }

    private init(_ root: URL, writing: Bool, fresh: Bool, publishing: Bool, expected: Identity?) throws {
        try Self.checkURL(root)
        self.writing = writing
        rootPath = publishing ? Self.directPath(root) : root.path
        let createRoot = fresh && !publishing
        let madeRoot = createRoot && mkdir(rootPath, Mode.directoryPermissions) == 0
        if createRoot, !madeRoot, errno != EEXIST {
            throw Problem("无法建立知识库目录，请检查目标路径和写入权限。")
        }
        let fd = open(rootPath, publishing ? Mode.directDirectory : Mode.directory)
        guard fd >= 0 else { throw Problem("目录不可访问或为符号链接。") }
        rootFD = fd
        if madeRoot {
            pending.append(Pending(parent: AT_FDCWD, name: rootPath, flags: AT_REMOVEDIR, identity: try .file(fd)))
        }
        let lock = writing ? LOCK_EX : LOCK_SH
        guard flock(fd, lock | LOCK_NB) == 0 else {
            let code = errno
            Policy.logger.warning("Library lock unavailable, errno \(code)")
            throw Problem("知识库正忙或磁盘不支持目录锁，请稍后重试或复制到本机磁盘。")
        }
        ownsLock = true
        if let expected {
            guard try identity() == expected else { throw LibraryFormat.changed }
        }
        if fresh {
            try Self.requireEmpty(fd)
            if publishing && !writing { return }
        }
        for name in [LibraryFormat.wiki, Policy.originals] {
            if fresh {
                guard mkdirat(fd, name, Mode.directoryPermissions) == 0 else {
                    throw Problem("无法创建知识库子目录。")
                }
            }
            let child = openat(fd, name, Mode.directory)
            guard child >= 0 else { throw Problem("知识库目录缺失或为符号链接。") }
            directories[name] = child
            if fresh {
                pending.append(Pending(parent: fd, name: name, flags: AT_REMOVEDIR, identity: try .file(child)))
            }
        }
    }

    deinit {
        for item in pending.reversed() { item.discardIfOwned() }
        for fd in directories.values { close(fd) }
        // A concurrent fork may briefly hold this same file description until exec.
        // Unlock after rollback; do not rely on our close being the last close.
        if ownsLock, flock(rootFD, LOCK_UN) != 0 {
            let code = errno
            Policy.logger.warning("Library unlock failed, errno \(code)")
        }
        close(rootFD)
    }

    /// Read from the locked directory, stopping at the first unexpected name.
    /// A large existing directory must never be collected in memory for a preview.
    private static func requireEmpty(_ fd: Int32) throws {
        let child = openat(fd, Mode.currentEntry, Mode.directory)
        guard child >= 0 else { throw Mode.directoryUnreadable }
        guard let stream = fdopendir(child) else {
            close(child)
            throw Mode.directoryUnreadable
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let row = readdir(stream) else {
                guard errno == 0 else { throw Mode.directoryUnreadable }
                return
            }
            let length = Int(row.pointee.d_namlen)
            let name = withUnsafeBytes(of: &row.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name == Mode.currentEntry || name == Mode.parentEntry { continue }
            var info = stat()
            guard name == Mode.finderMetadata, fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw Problem("目标目录已有文件，请选择空目录。")
            }
        }
    }

    private static func checkURL(_ url: URL) throws {
        guard url.isFileURL, url.path != "/", url.path.hasPrefix("/"), url.path.utf8.count < Int(PATH_MAX),
              url.host == nil || url.host == "" || url.host == "localhost",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.path.rangeOfCharacter(from: .controlCharacters) == nil, !url.pathComponents.contains(Mode.parentEntry),
              !url.pathComponents.contains(Mode.currentEntry) else { throw Problem("请选择有效的本地路径。") }
    }

    static func requireSeparateDestination(_ destination: URL, outside root: URL) throws {
        try checkURL(destination)
        try checkURL(root)
        let manager = FileManager.default
        let library = root.standardizedFileURL.resolvingSymlinksInPath()
        // The destination may not exist yet. Its parent must already exist.
        let parent = destination.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        var relation = FileManager.URLRelationship.other
        try manager.getRelationship(&relation, ofDirectoryAt: library, toItemAt: parent)
        guard relation == .other, destination.standardizedFileURL.path != library.path else {
            throw Problem("请把备份或分享副本保存在当前知识库之外。")
        }
    }

    private static func data(fd: Int32, limit: Int, internalFile: Bool) throws -> Data {
        guard fd >= 0 else { throw Problem("文件丢失、无读取权限或路径含有符号链接。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? file.close() }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              !internalFile || attributes.st_nlink == 1 else {
            throw Problem("仅接受普通文件，库内不支持硬链接。")
        }
        guard attributes.st_size > 0, attributes.st_size <= limit else {
            throw Problem("文件为空或超出可读大小上限（\(limit) 字节）。")
        }
        guard let content = try file.read(upToCount: Int(attributes.st_size) + 1),
              content.count == Int(attributes.st_size) else {
            throw Problem("读取时文件发生变化，请重试。")
        }
        return content
    }

    private static func directPath(_ url: URL) -> String {
        // macOS uses fixed aliases for temporary locations. Never resolve user-controlled symlinks.
        Mode.systemAliases.contains(where: { url.path.hasPrefix($0) }) ? Mode.privateRoot + url.path : url.path
    }

    /// Inspect a selected folder before deciding whether it is a library or
    /// an import source. Never follow a link to make the decision.
    static func inspectRoot<T>(_ url: URL, _ inspect: (Int32) throws -> T) throws -> T {
        try checkURL(url)
        let path = directPath(url)
        let decoded = url.path(percentEncoded: false)
        guard url.baseURL == nil, path.utf8.count < Int(PATH_MAX),
              decoded == url.path || decoded == url.path + "/" else { throw Mode.directoryUnreadable }
        let fd = open(path, Mode.directDirectory)
        guard fd >= 0 else { throw Mode.directoryUnreadable }
        defer { close(fd) }
        return try inspect(fd)
    }

    static func readImport(_ url: URL) throws -> Data {
        try checkURL(url)
        return try data(fd: open(directPath(url), Mode.read | O_NOFOLLOW_ANY), limit: Policy.maxBytes, internalFile: false)
    }

    private var disk: MarkdownDisk {
        var reader = MarkdownDisk(root: URL(fileURLWithPath: rootPath, isDirectory: true), fd: rootFD)
        reader.transactionFiles = transactionFiles
        reader.captureForWriting = writing && markdown == nil
        return reader
    }

    func createMarkdown(_ marker: MarkdownPolicy.Marker) throws {
        try add(MarkdownPolicy.encoded(marker), to: Policy.manifest)
        try verifyDirectories()
        markdown = try MarkdownVolume(disk: disk, marker: marker)
        pending.removeAll()
    }

    func bindIdentity(_ data: Data, at path: String, original: Data, verify: () throws -> Library) throws -> Library {
        guard let markdown, try manifestBytes() == original else { throw MarkdownPolicy.conflict }
        let transaction = try WikiFileTransaction(rootFD: rootFD, native: true)
        if markdown.inventory.files[path] != nil { try disk.requireUnchanged(path, since: markdown.inventory) }
        try transaction.write(data, to: path, replacing: markdown.inventory.files[path].map(LibraryFormat.sha))
        transactionFiles = transaction.rollbackPaths
        defer { transactionFiles.removeAll() }
        self.markdown = nil
        let result = try verify()
        try transaction.verify()
        try verifyDirectories()
        try Task.checkCancellation()
        transaction.finish(removing: [:], directories: [])
        return result
    }

    func authorize(_ grant: MCPAccess.Grant) { self.grant = grant }

    /// All supported manifests share the marker's schema, id and name fields.
    /// Check the raw header under this root lock before a native Markdown
    /// volume can scan articles, sidecars or images to derive its revision.
    func manifestBytes(expectedLibraryID: UUID? = nil) throws -> Data {
        let bytes = try disk.read(Policy.manifest, limit: Policy.maxManifest)
        let marker = try? JSONDecoder().decode(MarkdownPolicy.Marker.self, from: bytes)
        if let expectedLibraryID, marker?.id != expectedLibraryID {
            Policy.logger.warning("Library identity mismatch before reading document content")
            throw LibraryFormat.changed
        }
        if let marker, marker.schema == MarkdownPolicy.schema {
            guard try MarkdownPolicy.encoded(marker) == bytes else { throw MarkdownPolicy.invalid }
            let volume = try MarkdownVolume(disk: disk, marker: marker, grant: grant)
            if markdown == nil { markdown = volume }
            return try volume.manifest.encoded()
        }
        guard grant?.directoryProof == nil, markdown == nil else { throw MarkdownPolicy.staleGrant }
        return bytes
    }

    /// The immutable record keeps history, search offsets and checksums stable.
    /// Always check its user-facing Markdown and pictures before accepting it.
    func configure(_ manifest: LibraryFormat.Manifest) throws {
        guard manifest.hierarchical else { return }
        let plan = try WikiLayout(manifest)
        guard plan.slots == (manifest.wikiSlots ?? [:]) else { throw LibraryFormat.invalid }
        layout = plan
        for page in manifest.documents { pages[page.path] = page }
    }

    private func storage(_ path: String) -> String {
        pages[path].map(WikiLayout.record(for:)) ?? path
    }

    /// Derive exactly the same paths for cloud readiness and backup sizing.
    /// Never enumerate or follow arbitrary links from Markdown.
    func companions(_ page: LibraryFormat.Page) throws -> [String] {
        if markdown != nil { return [] }
        guard let entry = layout?.entries[page.id] else { return [] }
        let bytes = try rawRead(storage(page.path), limit: Policy.maxRecord)
        return try [entry.markdownPath] + entry.render(page, bytes: bytes, original: originalMarkdown).pictures.keys
    }

    private func originalMarkdown(_ path: String) throws -> Data {
        try rawRead(path, limit: Policy.maxRecord)
    }

    private func checkVisible(_ path: String, limit: Int, digest: String) throws {
        let bytes = try rawRead(path, limit: limit)
        let current = LibraryFormat.sha(bytes)
        if current != digest {
            // Only the exact pre-swap bytes can qualify for read-only recovery.
            // Never decide which version to overwrite on behalf of the user.
            let name = WikiFileTransaction.recoveryName(path, previous: digest, installed: current)
            let backup = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
            guard let prior = try? rawRead(backup, limit: limit), LibraryFormat.sha(prior) == digest else {
                throw LibraryFormat.changed
            }
            interrupted = true
            Policy.logger.warning("Interrupted Wiki update, verified prior version for recovery only")
        }
        if visible.updateValue(digest, forKey: path) == nil {
            visibleBytes += bytes.count
            guard visibleBytes <= WikiLayout.maxBytes else { throw WikiLayout.tooLarge }
        }
    }

    func read(_ path: String, limit: Int) throws -> Data {
        if path == Policy.manifest { return try manifestBytes() }
        if let markdown {
            if let bytes = markdown.staged[path] ?? markdown.canonical[path] {
                guard bytes.count <= limit else { throw LibraryFormat.invalid }
                return bytes
            }
            return try markdown.readResource(path, limit: limit)
        }
        let data = try rawRead(storage(path), limit: limit)
        if let page = pages[path], let entry = layout?.entries[page.id] {
            let rendered = try entry.render(page, bytes: data, original: originalMarkdown)
            try checkVisible(entry.markdownPath, limit: Policy.maxRecord, digest: LibraryFormat.sha(rendered.markdown))
            for (location, item) in rendered.pictures {
                try checkVisible(location, limit: Policy.maxBytes, digest: item.digest)
                imageDirectories.insert(entry.images)
            }
        }
        return data
    }

    private func rawRead(_ path: String, limit: Int) throws -> Data {
        try disk.requireResident(path)
        return try Self.data(fd: openat(rootFD, path, Mode.read | O_NOFOLLOW_ANY), limit: limit, internalFile: true)
    }

    func byteCount(_ path: String, limit: Int) throws -> Int {
        if let markdown, let data = markdown.canonical[path] { return data.count }
        let fd = openat(rootFD, storage(path), Mode.read | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw LibraryFormat.changed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size > 0, info.st_size <= limit else { throw LibraryFormat.changed }
        return Int(info.st_size)
    }

    /// A completed blob left after interruption can be reused, but never replaced.
    func addBlob(_ data: Data, to path: String) throws {
        if let current = try? read(path, limit: Policy.maxBytes), current == data { return }
        try add(data, to: path)
    }

    /// Staged files become visible under their final names only after all bytes are written.
    func add(_ data: Data, to path: String) throws {
        if let markdown, path.hasPrefix(LibraryFormat.wiki + MarkdownPolicy.separator) {
            guard markdown.staged[path] == nil, data.count <= Policy.maxRecord else { throw LibraryFormat.invalid }
            markdown.staged[path] = data
            return
        }
        let parent = try directory(for: path)
        let name = (path as NSString).lastPathComponent
        let temporary = "." + UUID().uuidString
        let fd = openat(parent, temporary, Mode.create, Mode.filePermissions)
        guard fd >= 0 else { throw Problem("写入失败，请检查目录权限和同名文件。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let index = pending.count
        pending.append(Pending(parent: parent, name: temporary, flags: 0, identity: try .file(fd)))
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard pending[index].identity.matches(parent, name: temporary),
              renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0 else {
            throw Problem("无法写入，目录中可能已有同名文件。未覆盖已有内容。")
        }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == .zero,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size == data.count,
              Identity(info) == pending[index].identity else { throw LibraryFormat.changed }
        pending[index].name = name
        pending[index].visible = info
        if (path as NSString).deletingLastPathComponent == Policy.originals {
            let digest = (name as NSString).deletingPathExtension
            pending[index].originalDigest = LibraryFormat.validDigest(digest) ? digest : LibraryFormat.sha(data)
        }
    }

    func identity() throws -> Identity { try Identity.file(rootFD) }

    /// Only used for a private conversion candidate. The scanner uses each
    /// visible Markdown file's mtime for sorting and reading positions.
    func preserveMigrationDates(_ manifest: LibraryFormat.Manifest) throws {
        guard committedMarkdown else { throw LibraryFormat.changed }
        let layout = try WikiLayout(manifest)
        for page in manifest.documents {
            try Task.checkCancellation()
            guard let path = layout.entries[page.id]?.markdownPath,
                  page.modified >= LibraryFormat.minDate, page.modified <= LibraryFormat.maxDate
            else { throw LibraryFormat.invalid }
            let fd = openat(rootFD, path, Mode.read | O_NOFOLLOW_ANY)
            guard fd >= 0 else { throw LibraryFormat.changed }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == geteuid() else { throw LibraryFormat.changed }
            let time = page.modified.timeIntervalSince1970
            let whole = floor(time)
            let nanos = Int((time - whole) * MarkdownDisk.Rule.nanosPerSecond)
            let modified = timespec(tv_sec: Int(whole), tv_nsec: nanos)
            guard futimens(fd, [info.st_atimespec, modified]) == 0 else { throw LibraryFormat.changed }
        }
        try verifyDirectories()
    }

    func verifyDirectories() throws {
        guard try identity().matches(AT_FDCWD, name: rootPath) else { throw LibraryFormat.changed }
        for (name, fd) in directories {
            guard try Identity.file(fd).matches(rootFD, name: name) else { throw LibraryFormat.changed }
        }
    }

    func verify(_ contents: [String: StoredFile]) throws {
        try verifyDirectories()
        for (path, file) in contents {
            try Task.checkCancellation()
            _ = try file.checkedRead(path, from: self)
        }
    }

    private func directory(for path: String) throws -> Int32 {
        let name = (path as NSString).deletingLastPathComponent
        if name.isEmpty { return rootFD }
        guard let fd = directories[name] else { throw Problem("未识别的文件目录。") }
        return fd
    }

    /// New records arrive through the same staging interface used by flat
    /// backups. Remove their old names only after publishing the new manifest.
    private func stageWiki(_ manifest: LibraryFormat.Manifest, in transaction: WikiFileTransaction) throws {
        guard manifest.hierarchical else { return }
        let plan = try WikiLayout(manifest)
        guard plan.slots == (manifest.wikiSlots ?? [:]) else { throw LibraryFormat.invalid }
        for path in plan.folders { try transaction.ensureDirectory(path) }
        var total = 0
        func install(_ path: String, digest: String, data: @autoclosure () throws -> Data) throws {
            if visible[path] == digest {
                try transaction.preserve(path, digest: digest)
            } else {
                let bytes = try data()
                guard LibraryFormat.sha(bytes) == digest else { throw LibraryFormat.changed }
                try transaction.write(bytes, to: path, replacing: visible[path])
            }
        }
        for page in manifest.documents {
            try Task.checkCancellation()
            guard let entry = plan.entries[page.id] else { throw LibraryFormat.invalid }
            let bytes = try rawRead(storage(page.path), limit: Policy.maxRecord)
            let rendered = try entry.render(page, bytes: bytes, original: originalMarkdown)
            total += rendered.markdown.count
            for image in rendered.pictures.values { total += try byteCount(image.path, limit: Policy.maxBytes) }
            guard total <= WikiLayout.maxBytes else { throw WikiLayout.tooLarge }
            if pages[page.path] == nil {
                let record = WikiLayout.record(for: page)
                try add(bytes, to: record)
                guard try rawRead(record, limit: Policy.maxRecord) == bytes else { throw LibraryFormat.changed }
                visible[page.path] = page.digest
            }
            try install(entry.markdownPath, digest: LibraryFormat.sha(rendered.markdown), data: rendered.markdown)
            for (location, image) in rendered.pictures {
                try install(location, digest: image.digest, data: rawRead(image.path, limit: Policy.maxBytes))
            }
        }
    }

    /// The manifest is the commit point. Readers see only entries from the published revision.
    func publish(_ data: Data, replacing prior: Data?) throws {
        guard !interrupted else { throw Mode.recover }
        let next = try LibraryFormat.Manifest.validated(data)
        if let markdown {
            guard let prior, next.id == markdown.marker.id, next.hierarchical,
                  try manifestBytes() == prior else { throw MarkdownPolicy.conflict }
            try verifyDirectories()
            try markdown.publish(next, rootFD: rootFD, verifyRoot: verifyDirectories)
            // A temporarily absent Markdown file can still own the only copy
            // of a shared original through its retained per-document record.
            for (id, record) in markdown.records where markdown.paths[id] == nil {
                reservedOriginals.formUnion((record.sources ?? []).map(\.path))
            }
            pending.removeAll()
            committedMarkdown = true
            self.markdown = nil
            layout = nil
            pages.removeAll()
            return
        }
        guard next.hierarchical || layout == nil else {
            throw Problem("目标知识库已经按目录存储，不能用旧版格式覆盖。")
        }
        let transaction = try next.hierarchical ? WikiFileTransaction(rootFD: rootFD) : nil
        if let transaction {
            try stageWiki(next, in: transaction)
            try transaction.verify()
            try verifyDirectories()
            Policy.logger.info("Verified Wiki layout, documents: \(next.documents.count, privacy: .public), folders: \(next.hierarchy.count, privacy: .public)")
        }
        let staging = "." + UUID().uuidString
        try add(data, to: staging)
        if let prior {
            try LibraryOpening.requireCurrentManifest(root: URL(fileURLWithPath: rootPath, isDirectory: true), fd: rootFD)
            guard try read(Policy.manifest, limit: Policy.maxManifest) == prior else {
                throw Problem("清单已被修改，请重新加载知识库。")
            }
        }
        let flags = prior == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(rootFD, staging, rootFD, Policy.manifest, flags) == 0 else {
            throw Problem("无法提交新版知识库清单。")
        }
        pending.removeAll()
        transaction?.finish(removing: visible, directories: (layout?.folders ?? []).union(imageDirectories))
    }

    /// Keep the backup locked and its staged files eligible for rollback until
    /// the original library's manifest has committed. A crash may leave a copy,
    /// but cannot publish a deletion before the recovery files are present.
    func withPreparedBackup(_ manifest: Data, contents: [String: StoredFile], commit: () throws -> Void) throws {
        try add(manifest, to: Policy.manifest)
        try verify(contents)
        guard try read(Policy.manifest, limit: Policy.maxManifest) == manifest else { throw LibraryFormat.changed }
        try commit()
        pending.removeAll()
    }

    func retire(_ path: String, ifMatching previous: StoredFile) {
        if committedMarkdown, path.hasPrefix(LibraryFormat.wiki + MarkdownPolicy.separator) ||
            reservedOriginals.contains(path) { return }
        let path = storage(path)
        guard let parent = try? directory(for: path),
              let bytes = try? rawRead(path, limit: previous.count), bytes.count == previous.count,
              LibraryFormat.sha(bytes) == previous.digest,
              unlinkat(parent, (path as NSString).lastPathComponent, 0) == 0 else {
            Policy.logger.warning("Old resource retained after manifest publication")
            return
        }
    }
}
