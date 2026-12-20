import Darwin
import Foundation
import OSLog

/// Per-user opt-in only. Neither an attached library nor a request supplies a grant.
package enum MCPAccess {
    package static let filename = "mcp-access.json"
    package static let maxLibraries = 32
    package static let maxFolderRoots = 256
    package static let defaultImagePreviews = false
    static let maxBytes = 256 * 1024

    private enum Mode {
        static let directory = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        static let read = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
        static let create = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
        static let file = mode_t(S_IRUSR | S_IWUSR)
        static let permissions = mode_t(S_IRWXU | S_IRWXG | S_IRWXO | S_ISUID | S_ISGID | S_ISVTX)
        static let unsafeDirectory = mode_t(S_IWGRP | S_IWOTH)
        static let slash = "/", here = ".", parent = ".."
        static let aliases = ["/var/", "/tmp/", "/etc/"]
        static let systemRoot = "/private"
        static let staging = ".mcp-access-"
        static let invalid = Problem("本机 MCP 授权记录无效，已停止提供知识库内容。可在纸屿中撤回全部授权。")
        static let blocked = Problem("无法安全访问本机 MCP 授权目录或文件，请检查位置、权限与链接。")
        static let busy = Problem("本机 MCP 授权正在变更，请重试。")
        static let conflict = Problem("库标识或目录与现有授权冲突。请先撤回原授权。")
        static let selection = Problem("请选择 1 至 \(maxFolderRoots) 个不同的授权文件夹。")
        static let missing = Problem("授权文件夹已失效，已暂停此库的 MCP 访问。请重新选择范围或撤回授权。")
        static let path = Problem("MCP 授权路径无效。请选择绝对路径，不能使用磁盘根目录或符号链接。")
        static let full = Problem("MCP 授权数量或记录大小达到上限，最多可授权 \(maxLibraries) 个知识库。")
        static let failed = Problem("本机 MCP 授权未能保存，请检查目录权限和磁盘空间。")
        static let log = Logger(subsystem: Policy.subsystem, category: "mcp-access")
    }

    /// Lexical checks only. The UI can compare the loaded shelves even if a drive
    /// is offline. Every actual open still rejects symlinks in all components.
    package static func direct(_ url: URL) throws -> String {
        let path = url.path
        let decoded = url.path(percentEncoded: false)
        guard url.isFileURL, url.baseURL == nil, url.host?.isEmpty != false,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              path.hasPrefix(Mode.slash), path != Mode.slash, decoded == path || decoded == path + Mode.slash,
              !path.contains(Mode.slash + Mode.slash), !url.pathComponents.contains(Mode.here),
              !url.pathComponents.contains(Mode.parent),
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw Mode.path }
        let physical = Mode.aliases.contains(where: path.hasPrefix) ? Mode.systemRoot + path : path
        guard physical.utf8.count < Int(PATH_MAX) else { throw Mode.path }
        return physical
    }

    /// nil is reserved for whole-library access. A missing root suspends this library,
    /// even when the other roots are still present. Never follow a recycled folder name.
    package static func visibleFolders(_ roots: Set<UUID>?, in folders: [LibraryFolder]) throws -> Set<UUID>? {
        guard let roots else { return nil }
        guard !roots.isEmpty, roots.count <= maxFolderRoots else { throw Mode.selection }
        var children = [UUID?: [UUID]]()
        var known = Set<UUID>()
        for folder in folders {
            try Task.checkCancellation()
            guard known.insert(folder.id).inserted else { throw Mode.invalid }
            children[folder.parentID, default: []].append(folder.id)
        }
        guard roots.isSubset(of: known) else { throw Mode.missing }
        // Walk from the physical top in arbitrary manifest order, without recursion.
        var pending = (children[nil] ?? []).map { ($0, false) }
        var visible = Set<UUID>()
        while let (id, inherited) = pending.popLast() {
            try Task.checkCancellation()
            known.remove(id)
            let include = inherited || roots.contains(id)
            if include { visible.insert(id) }
            for child in children[id] ?? [] { pending.append((child, include)) }
        }
        guard known.isEmpty else { throw Mode.invalid }
        return visible
    }

    package struct Grant: Codable, Hashable, Sendable, Identifiable {
        package let id: UUID
        private let path: String
        package let folderIDs: Set<UUID>?
        package let imagePreviews: Bool
        package var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

        // A fixed CodingKeys enum would silently discard unknown keys, including misspelled scopes.
        private struct Field: CodingKey, Hashable {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
            static let id = Field(stringValue: "id"), path = Field(stringValue: "path")
            static let folderIDs = Field(stringValue: "folderIDs")
            static let imagePreviews = Field(stringValue: "imagePreviews")
            static let allowed: Set<Self> = [.id, .path, .folderIDs, .imagePreviews]
        }

        fileprivate init(id: UUID, root: URL, folderIDs: Set<UUID>?, imagePreviews: Bool) throws {
            if let folderIDs, folderIDs.isEmpty || folderIDs.count > maxFolderRoots { throw Mode.selection }
            self.id = id
            self.folderIDs = folderIDs
            self.imagePreviews = imagePreviews
            _ = try direct(root)
            path = root.path
        }

        private static func identifier(_ raw: String) throws -> UUID {
            guard let id = UUID(uuidString: raw), id.uuidString == raw.uppercased() else { throw Mode.invalid }
            return id
        }

        package init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            guard Field.allowed.isSuperset(of: fields.allKeys) else { throw Mode.invalid }
            let id = try Self.identifier(fields.decode(String.self, forKey: .id))
            let path = try fields.decode(String.self, forKey: .path)
            guard path.hasPrefix(Mode.slash), path.utf8.count < Int(PATH_MAX) else { throw Mode.invalid }
            let root = URL(fileURLWithPath: path, isDirectory: true)
            guard root.path == path else { throw Mode.invalid }
            var roots: Set<UUID>?
            // Only an absent field is a legacy grant. Explicit null and [] are invalid.
            if fields.contains(.folderIDs) {
                let raw = try fields.decode([String].self, forKey: .folderIDs)
                guard !raw.isEmpty, raw.count <= maxFolderRoots else { throw Mode.invalid }
                let ids = try Set(raw.map(Self.identifier))
                guard ids.count == raw.count else { throw Mode.invalid }
                roots = ids
            }
            // An existing grant covers text only. Reject explicit null and non-Boolean values.
            let previews = fields.contains(.imagePreviews)
                ? try fields.decode(Bool.self, forKey: .imagePreviews) : defaultImagePreviews
            try self.init(id: id, root: root, folderIDs: roots, imagePreviews: previews)
        }

        package func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: Field.self)
            try fields.encode(id, forKey: .id)
            try fields.encode(path, forKey: .path)
            if let folderIDs {
                try fields.encode(folderIDs.map(\.uuidString).sorted(), forKey: .folderIDs)
            }
            if imagePreviews { try fields.encode(imagePreviews, forKey: .imagePreviews) }
        }

        package func matches(_ library: Library) -> Bool {
            guard id == library.id, let candidate = try? direct(library.root) else { return false }
            return (try? direct(url)) == candidate
        }

        package func load() throws -> Library {
            try LibraryStore.loadAuthorized(self)
        }

        package func verifyRevision(_ revision: UUID) throws {
            guard folderIDs != nil || imagePreviews else { return }
            try LibraryStore.verifyAuthorized(self, revision: revision)
        }
    }

    private static func registry() throws -> Registry {
        try Registry(home: home(override: ProcessInfo.processInfo.environment[Policy.homeOverride]))
    }

    package static func home(override: String?) throws -> URL {
        guard let override else {
            return URL.applicationSupportDirectory.appending(path: Policy.app, directoryHint: .isDirectory)
        }
        guard override.hasPrefix(Mode.slash), override.utf8.count < Int(PATH_MAX),
              override.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw Mode.path }
        let home = URL(fileURLWithPath: override, isDirectory: true)
        _ = try direct(home)
        return home
    }

    package static func grants() throws -> [Grant] { try registry().grants() }
    package static func allow(_ library: Library, folderIDs: Set<UUID>? = nil,
                              imagePreviews: Bool = defaultImagePreviews, replacing previous: Grant? = nil) throws {
        try registry().allow(library, folderIDs: folderIDs, imagePreviews: imagePreviews, replacing: previous)
    }
    package static func revoke(id: UUID) throws { try registry().revoke(id: id) }
    package static func revokeAll() throws { try registry().revokeAll() }

    /// Never read the registry before taking the directory lock. Locking just
    /// the file would permit concurrent writers to lock different generations.
    struct Registry {
        let home: URL

        private enum Operation: String { case read, allow, revoke, clear }
        private typealias Identity = LibraryFiles.Identity

        private struct Stamp: Equatable {
            let identity: Identity
            let bytes: off_t
            let seconds: Int
            let nanos: Int

            init(_ info: stat, clearing: Bool = false) throws {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      info.st_uid == geteuid() else { throw Mode.blocked }
                if !clearing {
                    guard info.st_mode & Mode.permissions == Mode.file, info.st_size > 0,
                          info.st_size <= maxBytes else { throw Mode.invalid }
                }
                identity = Identity(info)
                bytes = info.st_size
                seconds = info.st_ctimespec.tv_sec
                nanos = info.st_ctimespec.tv_nsec
            }
        }

        func grants() throws -> [Grant] { try perform(.read) }

        func allow(_ library: Library, folderIDs: Set<UUID>? = nil,
                   imagePreviews: Bool = defaultImagePreviews, replacing previous: Grant? = nil) throws {
            let entry = try Grant(id: library.id, root: library.root, folderIDs: folderIDs, imagePreviews: imagePreviews)
            if let previous, !previous.matches(library) { throw Mode.conflict }
            // Check the preview and the selected files before taking the short registry lock.
            _ = try LibraryStore.loadAuthorized(entry, preview: library)
            try Task.checkCancellation()
            try perform(.allow) { records in
                if let index = records.firstIndex(where: { $0.matches(library) }) {
                    if previous == nil, records[index] == entry { return }
                    guard records[index] == previous else { throw Mode.busy }
                    records[index] = entry
                    return
                }
                guard previous == nil else { throw Mode.busy }
                let path = try direct(entry.url)
                guard !records.contains(where: { $0.id == entry.id || (try? direct($0.url)) == path }) else {
                    throw Mode.conflict
                }
                guard records.count < maxLibraries else { throw Mode.full }
                records.append(entry)
            }
        }

        func revoke(id: UUID) throws {
            try perform(.revoke) { $0.removeAll { $0.id == id } }
        }

        func revokeAll() throws { try perform(.clear) }

        /// Missing means no access. The server never initializes the desktop
        /// data directory, modifies permissions or creates a lock file.
        private func directory() throws -> Int32? {
            let fd = open(try direct(home), Mode.directory)
            if fd < 0, errno == ENOENT { return nil }
            guard fd >= 0 else { throw Mode.blocked }
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & Mode.unsafeDirectory == 0,
                  fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
                close(fd)
                throw Mode.blocked
            }
            return fd
        }

        private func verify(_ fd: Int32) throws {
            guard let current = try directory() else { throw Mode.busy }
            defer { close(current) }
            guard try Identity.file(current) == Identity.file(fd) else { throw Mode.busy }
        }

        @discardableResult
        private func perform(_ operation: Operation, update: ((inout [Grant]) throws -> Void)? = nil) throws -> [Grant] {
            let trace = UUID().uuidString
            let label = operation.rawValue
            do {
                guard let fd = try directory() else {
                    guard operation != .allow else { throw Mode.blocked }
                    return []
                }
                defer { close(fd) }
                let mode = operation == .read ? LOCK_SH : LOCK_EX
                guard flock(fd, mode | LOCK_NB) == 0 else { throw Mode.busy }
                defer { _ = flock(fd, LOCK_UN) }
                let clear = operation == .clear
                let previous = try stamp(in: fd, clearing: clear)
                let records = !clear ? try previous.map { try read($0, in: fd) } ?? [] : []
                var next = records
                try update?(&next)
                try verify(fd)
                guard try stamp(in: fd, clearing: clear) == previous else { throw Mode.busy }
                guard operation != .read else { return records }
                if next.isEmpty, previous != nil, clear || !records.isEmpty {
                    // Also works with a corrupt regular file or a full disk.
                    guard unlinkat(fd, filename, 0) == 0 else { throw Mode.failed }
                } else if next != records {
                    try publish(next, previous: previous, in: fd)
                }
                Mode.log.info("MCP grants \(label, privacy: .public) \(trace, privacy: .public) count=\(next.count)")
                return next
            } catch {
                Mode.log.error("MCP grants \(label, privacy: .public) failed \(trace, privacy: .public)")
                throw error
            }
        }

        private func stamp(in fd: Int32, clearing: Bool = false) throws -> Stamp? {
            var info = stat()
            if fstatat(fd, filename, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw Mode.blocked }
                return nil
            }
            return try Stamp(info, clearing: clearing)
        }

        private func read(_ expected: Stamp, in fd: Int32) throws -> [Grant] {
            let file = openat(fd, filename, Mode.read)
            guard file >= 0 else { throw Mode.blocked }
            defer { close(file) }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            var info = stat()
            guard fstat(file, &info) == 0, try Stamp(info) == expected,
                  let data = try handle.read(upToCount: Int(expected.bytes) + 1), data.count == expected.bytes,
                  let records = try? JSONDecoder().decode([Grant].self, from: data), records.count <= maxLibraries,
                  Set(records.map(\.id)).count == records.count,
                  try Set(records.map { try direct($0.url) }).count == records.count else { throw Mode.invalid }
            return records
        }

        private func publish(_ entries: [Grant], previous: Stamp?, in fd: Int32) throws {
            let bytes = try JSONEncoder().encode(entries)
            guard bytes.count <= maxBytes else { throw Mode.full }
            let name = Mode.staging + UUID().uuidString
            let file = openat(fd, name, Mode.create, Mode.file)
            guard file >= 0 else { throw Mode.failed }
            defer { close(file) }
            let identity = try Identity.file(file)
            var committed = false
            defer {
                if !committed, identity.matches(fd, name: name) { _ = unlinkat(fd, name, 0) }
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try Task.checkCancellation()
            try verify(fd)
            var info = stat()
            let flags = previous == nil ? UInt32(RENAME_EXCL) : 0
            guard fstat(file, &info) == 0, try Stamp(info).bytes == bytes.count,
                  identity.matches(fd, name: name), try stamp(in: fd) == previous,
                  renameatx_np(fd, name, fd, filename, flags) == 0 else { throw Mode.failed }
            committed = true
        }
    }
}
