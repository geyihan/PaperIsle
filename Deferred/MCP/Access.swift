import Foundation
import OSLog

/// Explicit, per-user grants. The portable library is never a source of permission.
package enum MCPAccess {
    static let homeKey = "PAPERISLE_HOME"
    static let filename = "mcp-access.json"
    static let maxLibraries = 32
    static let maxBytes = 256 * 1024
    private static let writeLock = NSLock()

    package struct Grant: Codable, Hashable {
        package let id: UUID
        let path: String
        package var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

        /// A different library at the same location must be authorized again.
        package func load() throws -> Library {
            guard try canonical(url).path == path else { throw Problem("授权目录已改变。") }
            let library = try LibraryStore.load(at: url)
            guard library.id == id else { throw Problem("授权库身份已改变。") }
            return library
        }
    }

    private static func canonical(_ url: URL) throws -> URL {
        guard url.isFileURL, url.host == nil || url.host?.isEmpty == true,
              url.path.hasPrefix("/"), url.path.utf8.count < Int(PATH_MAX),
              url.path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("知识库位置无效。")
        }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func registryURL() throws -> URL {
        let directory: URL
        if let custom = ProcessInfo.processInfo.environment[homeKey] {
            guard custom.hasPrefix("/"), custom != "/" else { throw Problem("纸屿数据目录无效。") }
            directory = URL(fileURLWithPath: custom, isDirectory: true)
        } else {
            directory = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: false).appendingPathComponent(Policy.app)
        }
        return try canonical(directory).appendingPathComponent(filename)
    }

    /// The MCP process re-reads this small file on every call. Missing means deny all.
    package static func grants() throws -> [Grant] {
        try read(from: registryURL())
    }

    static func read(from file: URL) throws -> [Grant] {
        let invalid = Problem("本地 MCP 授权记录无效，已停止提供知识库内容。")
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd != -1 else {
            if errno == ENOENT { return [] }
            throw invalid
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_size > 0, info.st_size <= maxBytes,
              let data = try handle.read(upToCount: maxBytes + 1), data.count == info.st_size,
              let entries = try? JSONDecoder().decode([Grant].self, from: data),
              entries.count <= maxLibraries,
              Set(entries.map(\.id)).count == entries.count,
              Set(entries.map(\.path)).count == entries.count else { throw invalid }
        for record in entries {
            guard record.path.hasPrefix("/"), record.path != "/",
                  record.path.utf8.count < Int(PATH_MAX),
                  record.path.rangeOfCharacter(from: .controlCharacters) == nil,
                  record.url.standardizedFileURL.path == record.path else { throw invalid }
        }
        return entries
    }

    package static func authorizedRoots() throws -> [URL] {
        try grants().compactMap { grant in
            guard (try? grant.load()) != nil else { return nil }
            return grant.url
        }
    }

    package static func isAllowed(_ root: URL) throws -> Bool {
        let path = try canonical(root).path
        guard let grant = try grants().first(where: { $0.path == path }) else { return false }
        return (try? grant.load()) != nil
    }

    package static func isAllowed(_ library: Library) throws -> Bool {
        let path = try canonical(library.root).path
        return try grants().contains { $0.path == path && $0.id == library.id }
    }

    package static func setAllowed(_ allowed: Bool, for root: URL) throws {
        try change(allowed, root: root, file: registryURL())
    }

    package static func allow(_ library: Library) throws {
        try change(true, root: library.root, file: registryURL(), expectedID: library.id)
    }

    package static func revoke(id: UUID) throws {
        try revoke(id: id, file: registryURL())
    }

    static func revoke(id: UUID, file: URL) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        let entries = try read(from: file)
        guard entries.contains(where: { $0.id == id }) else { return }
        try write(entries.filter { $0.id != id }, file: file)
    }

    static func change(_ allowed: Bool, root: URL, file: URL, expectedID: UUID? = nil) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        let url = try canonical(root)
        guard url.path != "/" else { throw Problem("不能授权磁盘根目录。") }
        var entries = try read(from: file)
        entries.removeAll { $0.path == url.path || $0.path == root.standardizedFileURL.path }
        if allowed {
            let library = try LibraryStore.load(at: url)
            if let expectedID, library.id != expectedID {
                throw Problem("知识库已被替换，无法授权。")
            }
            guard !entries.contains(where: { $0.id == library.id }) else {
                throw Problem("另一个路径已授权此知识库。请先撤回原授权。")
            }
            guard entries.count < maxLibraries else { throw Problem("授权库数量已达上限。") }
            entries.append(Grant(id: library.id, path: url.path))
        }
        try write(entries, file: file)
    }

    private static func write(_ entries: [Grant], file: URL) throws {
        let bytes = try JSONEncoder().encode(entries)
        guard bytes.count <= maxBytes else { throw Problem("授权记录超过容量限制。") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try bytes.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        Policy.logger.info("MCP grants updated, count=\(entries.count, privacy: .public)")
    }
}
