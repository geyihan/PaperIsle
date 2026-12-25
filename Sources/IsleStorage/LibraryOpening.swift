import Darwin
import Foundation
import OSLog
import IsleCore

/// A folder picker accepts both ordinary material and a complete existing
/// library. An incomplete library must never fall through to ordinary import.
package struct LibraryOpening: Sendable {
    private enum Rule {
        static let parent = "../"
        static let current = "."
        static let placeholder = "." + Policy.manifest + ".icloud"
        static let writable = W_OK | X_OK
        static let oneLink: nlink_t = 1
        static let invalid = Problem("无法安全读取目录或清单。请选择原始文件夹，避免替身和符号链接。")
        static let stale = Problem("预览后知识库或目录已变化，请重新检查。")
        static let incomplete = Problem("知识库尚未完整下载或清单缺失。请在访达中下载整个知识库文件夹后重试。")
        static let rootRequired = Problem("请选择包含 \(Policy.manifest) 的知识库根文件夹。")
        static let backup = Problem("这是纸屿备份。请在「备份与恢复」中还原到独立目录。")
        static let readOnly = "文件夹写入权限不足，仅能以只读方式打开。"
        static let cloudConflict = Problem("iCloud 中的知识库存在冲突。请先在访达中核对文件版本，再重新打开。")
        static let downloading = Problem("正在等待 iCloud 云盘下载或更新。下载完成后请重新检查。")
        static let downloadsPerPass = Policy.maxBatchFiles
        static let cloudKeys: Set<URLResourceKey> = [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey
        ]
        static let directories = [LibraryFormat.wiki, Policy.originals]
    }

    package let library: Library
    package let cloud: Bool
    package let readOnlyReason: String?
    let directory: LibraryFiles.Identity
    let digest: String

    /// Missing files, permission failures and placeholders are different
    /// outcomes. Only a genuine absence is allowed to select ordinary import.
    private static func item(_ name: String, in fd: Int32) throws -> stat? {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 { return info }
        guard errno == ENOENT else { throw Rule.invalid }
        return nil
    }

    enum CloudState: Equatable {
        case local, current, downloading, conflict

        init(ubiquitous: Bool, conflict: Bool, status: URLUbiquitousItemDownloadingStatus?, dataless: Bool) {
            if conflict { self = .conflict }
            else if dataless || status == .notDownloaded || status == .downloaded { self = .downloading }
            else { self = ubiquitous ? .current : .local }
        }

        static func inspect(_ url: URL, info: stat) throws -> Self {
            // Build a fresh URL so the confirmation does not use file-picker
            // metadata cached before the last iCloud synchronization.
            let path = URL(fileURLWithPath: url.path, isDirectory: false)
            let values = try path.resourceValues(forKeys: Rule.cloudKeys)
            return Self(ubiquitous: values.isUbiquitousItem == true,
                        conflict: values.ubiquitousItemHasUnresolvedConflicts == true,
                        status: values.ubiquitousItemDownloadingStatus,
                        dataless: info.st_flags & UInt32(SF_DATALESS) != .zero)
        }
    }

    private static func requestIfNeeded(_ url: URL, state: CloudState, download: Bool) throws -> Bool {
        switch state {
        case .local, .current: return false
        case .conflict: throw Rule.cloudConflict
        case .downloading:
            if download {
                do { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
                catch { throw Rule.incomplete }
            }
            return true
        }
    }

    /// A long-lived mounted library may acquire a conflict after it opened.
    /// Reject stale or unavailable iCloud metadata before replacing the manifest.
    static func requireCurrentManifest(root: URL, fd: Int32) throws {
        guard let info = try item(Policy.manifest, in: fd), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == Rule.oneLink else { throw Rule.stale }
        let url = root.appending(path: Policy.manifest)
        if try requestIfNeeded(url, state: CloudState.inspect(url, info: info), download: false) {
            throw Rule.downloading
        }
    }

    private static func checkCloudFiles(_ manifest: LibraryFormat.Manifest, folder: LibraryFiles, root: URL,
                                        fd: Int32, download: Bool) throws {
        var requested = 0
        var seen = Set<String>()
        func check(_ paths: [String]) throws {
            for path in paths where seen.insert(path).inserted {
                guard let info = try item(path, in: fd) else { throw Rule.incomplete }
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == Rule.oneLink else { throw Rule.invalid }
                let url = root.appending(path: path, directoryHint: .notDirectory)
                if try requestIfNeeded(url, state: CloudState.inspect(url, info: info), download: download) {
                    requested += 1
                    if requested >= Rule.downloadsPerPass { throw Rule.downloading }
                }
            }
        }
        for page in manifest.documents {
            try Task.checkCancellation()
            let record = manifest.hierarchical ? WikiLayout.record(for: page) : page.path
            let before = requested
            try check([record] + page.sources.map(\.path))
            if manifest.hierarchical, requested == before { try check(folder.companions(page)) }
        }
        guard requested == .zero else { throw Rule.downloading }
    }

    package static func inspect(_ root: URL, download: Bool = false) throws -> Self? {
        try inspect(root, expecting: nil, download: download)
    }

    package func confirmed(writable: Bool) throws -> Self {
        guard let current = try Self.inspect(library.root, expecting: self, download: false) else { throw Rule.stale }
        if writable, let reason = current.readOnlyReason { throw Problem(reason) }
        return current
    }

    private static func inspect(_ root: URL, expecting prior: Self?, download: Bool) throws -> Self? {
        try Task.checkCancellation()
        return try LibraryFiles.inspectRoot(root) { fd in
            let identity = try LibraryFiles.Identity.file(fd)
            if let prior, prior.directory != identity { throw Rule.stale }
            guard let manifest = try item(Policy.manifest, in: fd) else {
                guard prior == nil else { throw Rule.stale }
                if try item(Rule.placeholder, in: fd) != nil {
                    if download, try MarkdownDownload().request(root: root, fd: fd, allowLegacy: true) {
                        throw Rule.downloading
                    }
                    throw Rule.incomplete
                }
                if try item(BackupRecord.metadataName, in: fd) != nil,
                   try item(BackupRecord.payload(in: root).lastPathComponent, in: fd) != nil { throw Rule.backup }
                if try Rule.directories.allSatisfy({ try item($0, in: fd) != nil }) { throw Rule.incomplete }
                if Rule.directories.contains(root.lastPathComponent),
                   try item(Rule.parent + Policy.manifest, in: fd) != nil { throw Rule.rootRequired }
                return nil
            }
            guard manifest.st_mode & S_IFMT == S_IFREG, manifest.st_nlink == Rule.oneLink else { throw Rule.invalid }
            if root.lastPathComponent == BackupRecord.payload(in: root).lastPathComponent,
               try item(Rule.parent + BackupRecord.metadataName, in: fd) != nil { throw Rule.backup }
            if download, try MarkdownDownload().request(root: root, fd: fd, allowLegacy: true) {
                throw Rule.downloading
            }
            let metadata = root.appending(path: Policy.manifest, directoryHint: .notDirectory)
            let state = try CloudState.inspect(metadata, info: manifest)
            guard try !requestIfNeeded(metadata, state: state, download: download) else { throw Rule.downloading }
            let cloud = state == .current || FileManager.default.isUbiquitousItem(at: root)
            let folder = try LibraryFiles(publication: root)
            guard try folder.identity() == identity else { throw Rule.stale }
            var digest: String?
            let library = try LibraryStore.inspectOpening(folder, at: root) { model, bytes in
                guard model.folderRecovery == nil else { throw Rule.backup }
                let fingerprint = LibraryFormat.sha(bytes)
                if let prior, prior.digest != fingerprint { throw Rule.stale }
                if cloud && folder.markdown == nil { try checkCloudFiles(model, folder: folder, root: root, fd: fd, download: download) }
                digest = fingerprint
            }
            guard let digest else { throw Rule.stale }
            let writable = !folder.interrupted && Rule.directories.allSatisfy { faccessat(fd, $0, Rule.writable, AT_EACCESS) == 0 } &&
                faccessat(fd, Rule.current, Rule.writable, AT_EACCESS) == 0
            Policy.logger.info("Verified library folder, cloud: \(cloud, privacy: .public), documents: \(library.documents.count, privacy: .public)")
            return Self(library: library, cloud: cloud, readOnlyReason: writable ? nil : folder.recoveryReason ?? Rule.readOnly,
                        directory: identity, digest: digest)
        }
    }
}
