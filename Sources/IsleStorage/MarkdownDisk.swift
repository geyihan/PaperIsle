import Darwin
import Foundation
import IsleCore
import OSLog

/// The caller owns the lock and descriptor. Every lookup starts at that descriptor.
struct MarkdownDisk {
    struct ResourceStamp {
        let info: stat
        let cloud: Bool
    }

    struct Inventory {
        let folders: [String: String]
        let files: [String: Data]
        let modified: [String: Date]
        let stamps: [String: stat]
    }

    enum Rule {
        static let root = MarkdownPolicy.root, parent = "..", separator = MarkdownPolicy.separator
        static let slash = UInt8(ascii: "/")
        static let dot = ".", hidden = UInt8(ascii: "."), finder = ".DS_Store", placeholder = ".icloud"
        static let markdown = MarkdownPolicy.markdown
        static let hexadecimal = Set("0123456789abcdef".utf8)
        static let forbidden = CharacterSet.controlCharacters.union(.init(charactersIn: "/\\:"))
        static let directory = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        static let file = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY
        static let depth = 64, folders = Policy.maxTopics, entries = WikiLayout.maxFiles
        static let directoryLimit = folders + 2 // Includes the library root and Wiki.
        static let originals = Policy.maxTopics * Policy.maxFiles
        static let resources = originals + originals // Each original may also have a visible picture.
        static let resourcesDuringReplacement = resources + resources
        static let nanosPerSecond: Double = 1_000_000_000
        static let unsafe = Problem("知识库目录含有非法路径、链接、冲突或未知元数据，已停止读取。")
        static let incomplete = Problem("知识库尚未下载完成、云端状态不明或存在冲突，请在访达中核对后重试。")
        static let limit = Problem("知识库目录层级、条目数量或文件大小超限，已停止读取。")
        static let unmanagedContent = Problem("原目录或配图目录中还有纸屿未管理的文件，可能包括隐藏文件。未移除目录，请先在访达中核对。")
        static let retainedImages = Problem("配图仍需使用即将移除的原目录。请让配图随文档移动，或保留原目录。")
        static let cloudKeys: Set<URLResourceKey> = [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey
        ]
    }

    private struct Scan {
        var folders = [String: String]()
        var files = [String: Data]()
        var modified = [String: Date]()
        var entries = 0, metadata = 0, bytes = 0
        var sources = false
        var stamps: [String: stat] = [:]
        /// During commit only, inspect names and cloud state without rereading bodies.
        var expectedFiles: Set<String>?
        var folderLimit = Rule.directoryLimit
    }

    private let root: URL
    private let fd: Int32
    private let service: MarkdownDownload.Service
    var transactionFiles = Set<String>()
    var captureForWriting = false
    /// Set only for an explicit download pass, never during a load or MCP request.
    var downloads: MarkdownDownload?

    init(root: URL, fd: Int32, service: MarkdownDownload.Service = .system) {
        self.root = root
        self.fd = fd
        self.service = service
    }

    func inventory(anchorsOnly: Bool = false, allowedFolders: Set<String>? = nil) throws -> Inventory {
        try Task.checkCancellation()
        if let allowedFolders {
            guard allowedFolders.count <= Rule.folders + 1 else { throw Rule.limit }
            for folder in allowedFolders {
                try Task.checkCancellation()
                try Self.validateWiki(Self.components(folder))
            }
        }
        var scan = Scan()
        try withRoot { volume, identity in
            scan.folders[Rule.root] = identity
            try walk(fd, path: Rule.root, depth: .zero, volume: volume, anchorsOnly: anchorsOnly,
                     allowedFolders: allowedFolders, scan: &scan)
        }
        guard scan.sources, scan.folders[LibraryFormat.wiki] != nil, scan.files[Policy.manifest] != nil
        else { throw Rule.incomplete }
        if downloads?.pending == true { throw MarkdownDownload.Waiting() }
        Policy.logger.debug("Checked Markdown inventory: \(scan.folders.count) directories, \(scan.modified.count) articles")
        return Inventory(folders: scan.folders, files: scan.files, modified: scan.modified, stamps: scan.stamps)
    }

    /// The advisory lock does not prevent external editors or cloud delivery.
    /// A digest alone cannot distinguish an identical-byte replacement.
    func requireUnchanged(_ path: String, since source: Inventory, resource: ResourceStamp? = nil) throws {
        if let prior = source.stamps[path] {
            try checkCloud(path, info: prior)
        } else {
            guard source.files[path] == nil, let resource else { throw MarkdownPolicy.conflict }
            try verifyResource(path, prior: resource)
        }
    }

    /// No implicit download. Staged removals and swaps still have their
    /// rollback copies while the transaction verifies this projected tree.
    func verifyProjection(files: Set<String>, folders: Set<String>, unchanged: [String: stat],
                          since source: Inventory) throws {
        guard downloads == nil else { throw Rule.unsafe }
        // Retiring directories still exist until the rollback window closes.
        let expectedFolders = folders.union(source.folders.keys)
        var scan = Scan(stamps: unchanged, expectedFiles: files, folderLimit: expectedFolders.count)
        try withRoot { volume, identity in
            scan.folders[Rule.root] = identity
            try walk(fd, path: Rule.root, depth: .zero, volume: volume, anchorsOnly: false,
                     allowedFolders: nil, scan: &scan)
        }
        guard scan.sources, scan.expectedFiles?.isEmpty == true,
              Set(scan.folders.keys) == expectedFolders,
              source.folders.allSatisfy({ scan.folders[$0.key] == $0.value }) else {
            throw MarkdownPolicy.conflict
        }
    }

    /// No arbitrary paths from Markdown or metadata can be opened through this entry point.
    func read(_ path: String, limit: Int, observed: (ResourceStamp) throws -> Void = { _ in }) throws -> Data {
        try visitFile(path, limit: limit) { name, parent, info, maximum in
            try contents(path, name: name, parent: parent, info: info, limit: maximum, observed: observed)
        }
    }

    /// Check only resources named by the projected manifest. A local resource
    /// needs just two relative lookups, with no data read or cloud request.
    func verifyResource(_ path: String, prior: ResourceStamp?) throws {
        try MarkdownDownload.requireSingleName(path, placeholder: false, in: fd)
        if let prior {
            if prior.cloud {
                try checkCloud(path, info: prior.info)
            } else {
                try Self.check(Self.entry(path, in: fd, volume: prior.info.st_dev), against: prior.info)
            }
        } else {
            try requireResident(path)
        }
    }

    /// Only the referenced original's cloud state is needed. Do not read
    /// attachment payloads to decide which ones are missing.
    func inspectOriginal(_ item: LibraryFormat.Original) throws {
        try item.validate()
        try visitFile(item.path, limit: Policy.maxBytes) { _, _, info, maximum in
            guard info.st_size <= maximum else { throw Rule.limit }
            try checkCloud(item.path, info: info)
        }
    }

    private func visitFile<Value>(_ path: String, limit: Int,
                                  visit: (String, Int32, stat, Int) throws -> Value) throws -> Value {
        try Task.checkCancellation()
        guard limit > .zero, limit <= Policy.maxBytes else { throw Rule.limit }
        let parts = try Self.components(path)
        guard let first = parts.first, let name = parts.last else { throw Rule.unsafe }
        let maximum: Int
        switch first {
        case Policy.manifest where parts.count == 1:
            maximum = Policy.maxManifest
        case MarkdownPolicy.metadata where parts.count == 2 && MarkdownPolicy.recordID(name) != nil:
            maximum = Policy.maxRecord
        case Policy.originals where parts.count == 2:
            let ext = (name as NSString).pathExtension
            let digest = (name as NSString).deletingPathExtension
            guard Policy.extensions.contains(ext), LibraryFormat.validDigest(digest),
                  name == digest + Rule.dot + ext else { throw Rule.unsafe }
            maximum = AttachmentFormat.byteLimit(ext: ext)
        case LibraryFormat.wiki where name == MarkdownPolicy.anchor || Self.isArticle(name):
            try Self.validateWiki(Array(parts.dropLast()))
            maximum = Policy.maxRecord
        case LibraryFormat.wiki:
            try Self.validateImage(parts)
            maximum = Policy.maxBytes
        default: throw Rule.unsafe
        }
        return try withRoot { volume, _ in
            func descend(_ parent: Int32, _ index: Int) throws -> Value {
                let item = parts[index]
                if index == parts.count - 1 {
                    var probe = stat()
                    if downloads != nil, fstatat(parent, item, &probe, AT_SYMLINK_NOFOLLOW_ANY) != 0, errno == ENOENT {
                        let placeholder = Rule.dot + item + Rule.placeholder
                        let raw = (parts.dropLast() + [placeholder]).joined(separator: Rule.separator)
                        let info = try Self.entry(placeholder, in: parent, volume: volume)
                        try checkCloud(raw, info: info, placeholder: true)
                        throw Rule.incomplete
                    }
                    let info = try Self.entry(item, in: parent, volume: volume)
                    guard info.st_mode & S_IFMT == S_IFREG else { throw Rule.unsafe }
                    try MarkdownDownload.requireSingleName(item, placeholder: false, in: parent)
                    return try visit(item, parent, info, min(limit, maximum))
                }
                let info = try Self.entry(item, in: parent, volume: volume)
                let prefix = parts.prefix(index + 1).joined(separator: Rule.separator)
                return try withDirectory(prefix, name: item, parent: parent, info: info) { child in
                    try descend(child, index + 1)
                }
            }
            return try descend(fd, .zero)
        }
    }

    private static func validate(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= Int(NAME_MAX), name != Rule.root, name != Rule.parent,
              name == name.clean, name.rangeOfCharacter(from: Rule.forbidden) == nil else { throw Rule.unsafe }
        guard !name.lowercased().hasSuffix(Rule.placeholder) else { throw Rule.incomplete }
    }

    private static func components(_ path: String) throws -> [String] {
        guard !path.isEmpty, path.utf8.count < Int(PATH_MAX) else { throw Rule.unsafe }
        let parts = path.utf8.split(separator: Rule.slash, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        for part in parts { try validate(part) }
        return parts
    }

    private static func validateWiki(_ parts: [String]) throws {
        guard parts.first == LibraryFormat.wiki, parts.count <= Rule.depth + 1,
              parts.allSatisfy({ $0.utf8.first != Rule.hidden && !$0.lowercased().hasSuffix(WikiLayout.assets) })
        else { throw Rule.unsafe }
    }

    /// The renderer owns one leaf below a single assets directory. The caller
    /// verifies the full source digest, never treating this prefix as a checksum.
    private static func validateImage(_ parts: [String]) throws {
        guard let name = parts.last, let folder = parts.dropLast().last,
              folder.utf8.first != Rule.hidden, folder.hasSuffix(WikiLayout.assets),
              name.hasPrefix(WikiLayout.imagePrefix) else { throw Rule.unsafe }
        try validateWiki(Array(parts.dropLast(2)))
        let ext = (name as NSString).pathExtension
        let hex = name.dropFirst(WikiLayout.imagePrefix.count).prefix(WikiLayout.digestCharacters)
        guard hex.utf8.count == WikiLayout.digestCharacters, hex.utf8.allSatisfy(Rule.hexadecimal.contains),
              ext == ext.lowercased(), AttachmentFormat.kind(ext: ext) == .image,
              name == WikiLayout.imagePrefix + hex + Rule.dot + ext else { throw Rule.unsafe }
    }

    private static func isArticle(_ name: String) -> Bool {
        name.utf8.first != Rule.hidden && name.lowercased().hasSuffix(Rule.markdown)
    }

    // Directory identity must survive child edits. Timestamps used for race detection are separate.
    private static func identity(_ info: stat) -> String {
        let birth = info.st_birthtimespec
        return "\(info.st_dev):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec)"
    }

    static func check(_ info: stat, against prior: stat) throws {
        guard identity(info) == identity(prior), info.st_mode == prior.st_mode, info.st_nlink == prior.st_nlink,
              info.st_size == prior.st_size, info.st_flags == prior.st_flags,
              info.st_mtimespec.tv_sec == prior.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == prior.st_mtimespec.tv_nsec,
              info.st_ctimespec.tv_sec == prior.st_ctimespec.tv_sec,
              info.st_ctimespec.tv_nsec == prior.st_ctimespec.tv_nsec else { throw LibraryFormat.changed }
    }

    private static func descriptor(_ file: Int32) throws -> stat {
        var info = stat()
        guard fstat(file, &info) == .zero else { throw LibraryFormat.changed }
        return info
    }

    private static func entry(_ name: String, in parent: Int32, volume: dev_t) throws -> stat {
        try Task.checkCancellation()
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == .zero,
              info.st_dev == volume, info.st_mode & S_IFMT == S_IFDIR ||
                (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1) else { throw Rule.unsafe }
        return info
    }

    static func ready(ubiquitous: Bool?, conflict: Bool?, status: URLUbiquitousItemDownloadingStatus?) -> Bool {
        guard conflict != true, let ubiquitous else { return false }
        if ubiquitous { return conflict == false && status == .current }
        return status == nil || status == .current
    }

    /// Used for legacy records, including the backup envelope. These generated
    /// relative names are not editable Markdown, so use the cloud checks alone.
    func requireResident(_ path: String) throws {
        let info = try Self.entry(path, in: fd, volume: Self.descriptor(fd).st_dev)
        guard info.st_mode & S_IFMT == S_IFREG else { throw Rule.unsafe }
        try checkCloud(path, info: info)
    }

    @discardableResult
    private func checkCloud(_ path: String, info: stat, placeholder: Bool = false) throws -> Bool {
        let dataless = info.st_flags & UInt32(SF_DATALESS) != .zero
        guard !dataless || downloads != nil else { throw Rule.incomplete }
        let url = path == Rule.root ? root : root.appending(path: path, directoryHint: .notDirectory)
        guard url.path.utf8.count < Int(PATH_MAX) else { throw Rule.limit }
        // Only ask Foundation for metadata. Rebind the same relative name to the locked tree
        // on both sides of the lookup and open content exclusively via openat.
        try Self.check(Self.entry(path, in: fd, volume: info.st_dev), against: info)
        let fresh = URL(fileURLWithPath: url.path, isDirectory: info.st_mode & S_IFMT == S_IFDIR)
        let status = try (downloads?.service ?? service).inspect(fresh)
        try Self.check(Self.entry(path, in: fd, volume: info.st_dev), against: info)
        guard !placeholder, !dataless, status.ready else {
            guard let downloads, info.st_mode & S_IFMT == S_IFREG,
                  status.canDownload(placeholder: placeholder, dataless: dataless) else { throw Rule.incomplete }
            try downloads.enqueue(path, info: info, placeholder: placeholder)
            throw MarkdownDownload.Waiting()
        }
        return status.cloud
    }

    private func withRoot<Result>(_ body: (dev_t, String) throws -> Result) throws -> Result {
        let prior = try Self.descriptor(fd)
        guard prior.st_mode & S_IFMT == S_IFDIR else { throw Rule.unsafe }
        func verify() throws {
            try LibraryFiles.inspectRoot(root) { try Self.check(Self.descriptor($0), against: prior) }
        }
        try verify()
        try checkCloud(Rule.root, info: prior)
        let value = try body(prior.st_dev, Self.identity(prior))
        try Task.checkCancellation()
        try verify()
        return value
    }

    private func withDirectory<Result>(_ path: String, name: String, parent: Int32, info: stat,
                                       _ body: (Int32) throws -> Result) throws -> Result {
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Rule.unsafe }
        try checkCloud(path, info: info)
        let child = openat(parent, name, Rule.directory)
        guard child >= .zero else { throw LibraryFormat.changed }
        defer { close(child) }
        try Self.check(Self.descriptor(child), against: info)
        let result = try body(child)
        try Self.check(Self.entry(name, in: parent, volume: info.st_dev), against: info)
        return result
    }

    private func contents(_ path: String, name: String, parent: Int32, info: stat, limit: Int,
                          observed: (ResourceStamp) throws -> Void = { _ in }) throws -> Data {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { throw Rule.limit }
        let cloud = try checkCloud(path, info: info)
        guard info.st_size > .zero else { throw Rule.limit }
        let file = openat(parent, name, Rule.file)
        guard file >= .zero else { throw LibraryFormat.changed }
        defer { close(file) }
        try Self.check(Self.descriptor(file), against: info)
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        let expected = Int(info.st_size)
        var data = Data(capacity: expected)
        while data.count < expected {
            try Task.checkCancellation()
            guard let bytes = try handle.read(upToCount: min(Policy.mebibyte, expected - data.count)),
                  !bytes.isEmpty else { throw LibraryFormat.changed }
            data.append(bytes)
        }
        try Self.check(Self.descriptor(file), against: info)
        try Self.check(Self.entry(name, in: parent, volume: info.st_dev), against: info)
        if captureForWriting {
            try observed(ResourceStamp(info: info, cloud: cloud))
        }
        return data
    }

    private enum Item { case skip, directory, header, anchor, metadata, article }

    private static func classify(_ name: String, parent: String, directory: Bool) throws -> Item {
        if name == Rule.finder && !directory { return .skip }
        switch parent {
        case Rule.root:
            if name == Policy.manifest && !directory { return .header }
            if directory && [LibraryFormat.wiki, Policy.originals, MarkdownPolicy.metadata].contains(name) {
                return .directory
            }
            let key = Organization.key(name)
            guard !key.hasPrefix(MarkdownPolicy.metadata),
                  ![LibraryFormat.wiki, Policy.originals, Policy.manifest].map(Organization.key).contains(key)
            else { throw Rule.unsafe }
            return .skip
        case MarkdownPolicy.metadata:
            guard !directory, MarkdownPolicy.recordID(name) != nil else { throw Rule.unsafe }
            return .metadata
        default:
            if name == MarkdownPolicy.anchor && !directory {
                guard parent != LibraryFormat.wiki else { throw Rule.unsafe }
                return .anchor
            }
            if directory && name.lowercased().hasSuffix(WikiLayout.assets) { return .skip }
            if name.utf8.first == Rule.hidden {
                let key = Organization.key(name)
                guard !directory, !key.hasPrefix(MarkdownPolicy.metadata), !key.hasSuffix(Rule.markdown)
                else { throw Rule.unsafe }
                return .skip
            }
            if directory { return .directory }
            return isArticle(name) ? .article : .skip
        }
    }

    /// Include hidden and unmanaged entries. The normal scanner filters them,
    /// but a folder can only be retired if every entry will leave with it.
    static func visitNames(in parent: Int32, _ visit: (String) throws -> Void) throws {
        // An independent directory description leaves the borrowed descriptor's offset unchanged.
        let handle = openat(parent, Rule.root, Rule.directory)
        guard handle >= .zero else { throw Rule.unsafe }
        guard let stream = fdopendir(handle) else {
            close(handle)
            throw Rule.unsafe
        }
        defer { closedir(stream) }
        while true {
            try Task.checkCancellation()
            errno = .zero
            guard let row = readdir(stream) else {
                guard errno == .zero else { throw Rule.unsafe }
                break
            }
            let length = Int(row.pointee.d_namlen)
            let raw = withUnsafeBytes(of: &row.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            guard let name = raw else { throw Rule.unsafe }
            if name == Rule.root || name == Rule.parent { continue }
            try visit(name)
        }
    }

    private func walk(_ parent: Int32, path: String, depth: Int, volume: dev_t, anchorsOnly: Bool,
                      allowedFolders: Set<String>?, scan: inout Scan) throws {
        var seen = Set<String>()
        let articles = !anchorsOnly && (allowedFolders?.contains(path) ?? true)
        try Self.visitNames(in: parent) { name in
            let logicalName = try MarkdownDownload.logicalName(name)
            try Self.validate(logicalName)
            guard seen.insert(Organization.key(logicalName)).inserted else { throw Rule.unsafe }
            let child = path == Rule.root ? name : path + Rule.separator + name
            guard child.utf8.count < Int(PATH_MAX) else { throw Rule.limit }
            if transactionFiles.contains(child) { return }
            guard scan.entries < Rule.entries else { throw Rule.limit }
            scan.entries += 1
            let info = try Self.entry(name, in: parent, volume: volume)
            let item = try Self.classify(logicalName, parent: path, directory: info.st_mode & S_IFMT == S_IFDIR)
            let placeholder = name != logicalName
            guard !placeholder || (downloads != nil && item != .directory && item != .skip)
            else { throw Rule.incomplete }
            switch item {
            case .skip:
                guard info.st_flags & UInt32(SF_DATALESS) == .zero else { throw Rule.incomplete }
                return
            case .directory:
                if child == MarkdownPolicy.metadata && anchorsOnly { return }
                guard depth <= Rule.depth else { throw Rule.limit }
                try withDirectory(child, name: name, parent: parent, info: info) { next in
                    if child == Policy.originals {
                        scan.sources = true
                        return
                    }
                    if child != MarkdownPolicy.metadata {
                        guard scan.folders.count < scan.folderLimit else { throw Rule.limit }
                        scan.folders[child] = Self.identity(info)
                    }
                    try walk(next, path: child, depth: depth + 1, volume: volume, anchorsOnly: anchorsOnly,
                             allowedFolders: allowedFolders, scan: &scan)
                }
                return
            case .article:
                guard articles else { return }
                guard scan.modified.count < Policy.maxTopics else { throw Rule.limit }
                let time = info.st_mtimespec
                let date = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / Rule.nanosPerSecond)
                guard date >= LibraryFormat.minDate, date <= LibraryFormat.maxDate else { throw Rule.unsafe }
                scan.modified[child] = date
            case .metadata:
                guard scan.metadata < Rule.folders + Policy.maxTopics else { throw Rule.limit }
                scan.metadata += 1
            case .anchor, .header: break
            }
            let maximum = item == .header ? Policy.maxManifest : Policy.maxRecord
            if scan.expectedFiles != nil {
                guard scan.expectedFiles?.remove(child) != nil else { throw MarkdownPolicy.conflict }
                if let prior = scan.stamps[child] { try Self.check(info, against: prior) }
                try checkCloud(child, info: info)
                return
            }
            let bytes: Data
            do {
                if placeholder {
                    guard info.st_size <= maximum else { throw Rule.limit }
                    try checkCloud(child, info: info, placeholder: true)
                    throw Rule.incomplete
                }
                bytes = try contents(child, name: name, parent: parent, info: info,
                                     limit: min(maximum, Policy.maxLibrary - scan.bytes))
            } catch is MarkdownDownload.Waiting { return }
            guard scan.files.updateValue(bytes, forKey: child) == nil else { throw Rule.unsafe }
            if captureForWriting { scan.stamps[child] = info }
            scan.bytes += bytes.count
        }
    }
}
