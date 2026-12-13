import Foundation
import Darwin
import CryptoKit
import OSLog
import IsleCore

/// One-way imports. Confirming a missing file only forgets the corresponding source fingerprint.
/// The importer never edits a document and never writes to the selected Finder folder.
enum FolderSync {
    enum Settings {
        static let format = 1
        static let directory = "FinderLinks"
        static let recordExtension = "json"
        static let recordSize = Policy.maxRecord
        static let maxPaths = ImportScan.Limits.visited
        static let separator = ImportScan.Limits.root
        static let digestCharacters = Set("0123456789abcdef".utf8)
        static let digestLength = SHA256.byteCount * 2
        static let malformed = Problem("访达关联记录格式异常，保留原记录并暂停写入。")
        static let changed = Problem("同步来源或关联已变化，请重新检查。")
        static let disconnected = Problem("来源文件夹无法访问或已更换。原记录和已导入的文档都已保留。")
        static let log = Logger(subsystem: Policy.subsystem, category: "finder-sync")
    }

    struct Target: Codable, Equatable, Sendable {
        let libraryID: UUID
        let folderID: UUID?

        func check(_ library: Library) throws {
            guard library.id == libraryID,
                  folderID == nil || library.folders.contains(where: { $0.id == folderID }) else {
                throw Problem("目标知识库或文件夹已变化，请重新选择。")
            }
        }

        var filename: String {
            [libraryID, folderID].compactMap { $0?.uuidString }.joined(separator: "-") + "." + Settings.recordExtension
        }
    }

    struct Source: Codable, Equatable, Sendable {
        let path: String
        let device: dev_t
        let inode: ino_t

        var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

        private static func canonical(_ url: URL) throws -> String {
            let raw = url.path
            let slash = Settings.separator
            guard url.isFileURL, url.host == nil || url.host == "" || url.host == ImportScan.Limits.allowedHost,
                  url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
                  raw.hasPrefix(slash), raw != slash, !raw.contains(slash + slash),
                  raw.rangeOfCharacter(from: .controlCharacters) == nil,
                  !url.pathComponents.contains(ImportScan.Limits.dot), !url.pathComponents.contains(ImportScan.Limits.parent)
            else { throw Problem("请选择普通的本地文件夹。") }
            let alias = url.pathComponents.dropFirst().first.map(ImportScan.Limits.privateAliases.contains) ?? false
            let path = alias ? slash + ImportScan.Limits.privateRoot + raw : raw
            guard path.utf8.count < Int(PATH_MAX) else { throw Problem("来源路径超过系统限制。") }
            return path
        }

        static func open(_ input: URL, excluding excluded: [URL]) throws -> Self {
            let path = try canonical(input)
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let descriptor = Darwin.open(path, ImportScan.Limits.directory)
            guard descriptor >= 0 else { throw Settings.disconnected }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) == 0,
                  !folder.lastPathComponent.hasPrefix(ImportScan.Limits.dot) else { throw Settings.disconnected }
            let manager = FileManager.default
            for other in excluded {
                var inside = FileManager.URLRelationship.other
                var outside = FileManager.URLRelationship.other
                try manager.getRelationship(&inside, ofDirectoryAt: other, toItemAt: folder)
                try manager.getRelationship(&outside, ofDirectoryAt: folder, toItemAt: other)
                guard inside == .other, outside == .other else {
                    throw Problem("来源不能和纸屿的数据目录或已连接的知识库重叠。")
                }
            }
            var ancestor = folder
            while ancestor.path != Settings.separator {
                let fd = Darwin.open(ancestor.path, ImportScan.Limits.directory)
                guard fd >= 0 else { throw Settings.disconnected }
                defer { close(fd) }
                var marker = stat()
                guard fstatat(fd, Policy.manifest, &marker, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
                      !ImportScan.Limits.packages.contains(ancestor.pathExtension.lowercased()),
                      try ancestor.resourceValues(forKeys: [.isPackageKey]).isPackage != true else {
                    throw Problem("知识库、应用和文件包不能作为同步来源。")
                }
                ancestor.deleteLastPathComponent()
            }
            return Source(path: path, device: info.st_dev, inode: info.st_ino)
        }

        func validate() throws {
            guard path.utf8.count < Int(PATH_MAX), path.hasPrefix(Settings.separator),
                  path.rangeOfCharacter(from: .controlCharacters) == nil,
                  try Self.canonical(url) == path else { throw Settings.malformed }
        }

        func verify(excluding excluded: [URL]) throws {
            guard try Self.open(url, excluding: excluded) == self else { throw Settings.disconnected }
        }

        // A skipped, hidden, unreadable or invalid file is not evidence that it was deleted.
        // Do not follow a directory replaced with a symbolic link while testing a relative path.
        func missing(_ relative: String) -> Bool {
            var directory = Darwin.open(path, ImportScan.Limits.directory)
            guard directory >= 0 else { return false }
            defer { close(directory) }
            var source = stat()
            guard fstat(directory, &source) == 0, source.st_dev == device, source.st_ino == inode else { return false }
            let parts = relative.components(separatedBy: Settings.separator)
            guard let file = parts.last else { return false }
            for part in parts.dropLast() {
                let child = openat(directory, part, ImportScan.Limits.directory)
                guard child >= 0 else { return errno == ENOENT }
                close(directory)
                directory = child
            }
            var item = stat()
            return fstatat(directory, file, &item, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
        }
    }

    struct Record: Codable, Equatable, Sendable {
        let schema: Int
        let target: Target
        let source: Source
        var digests: [String: String]

        func encoded() throws -> Data {
            let contents = try JSONEncoder().encode(self)
            guard contents.count <= Settings.recordSize else { throw Problem("本机关联记录超过容量限制。") }
            return contents
        }

        func validate(for destination: Target) throws {
            guard schema == Settings.format, target == destination, digests.count <= Settings.maxPaths else {
                throw Settings.malformed
            }
            try source.validate()
            for (path, digest) in digests {
                let parts = path.components(separatedBy: Settings.separator)
                guard path.utf8.count < Int(PATH_MAX), parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(ImportScan.Limits.dot) }),
                      path.rangeOfCharacter(from: .controlCharacters) == nil,
                      !path.contains("\\"), let file = parts.last,
                      try file.checked("文件名", limit: Policy.maxFileName) == file,
                      Policy.extensions.contains((file as NSString).pathExtension.lowercased()),
                      digest.utf8.count == Settings.digestLength, digest.utf8.allSatisfy(Settings.digestCharacters.contains)
                else { throw Settings.malformed }
                for name in parts.dropLast() {
                    guard try Organization.folderName(name) == name else { throw Settings.malformed }
                }
            }
        }
    }

    struct Change: Identifiable, Sendable {
        enum Kind: String, Sendable { case added = "新增", modified = "修改", removed = "移除" }
        let id: String
        let kind: Kind
        let bytes: Int
        let file: ImportFile?
    }

    struct Pending: Sendable {
        let files: [ImportFile]
        let record: Record
    }

    struct Preview: Sendable {
        let record: Record
        let changes: [Change]
        let summary: ImportScan.Summary

        func prepare(_ selection: Set<String>, excluding: [URL]) throws -> Pending {
            guard selection.isSubset(of: Set(changes.map(\.id))) else { throw Settings.changed }
            try record.source.verify(excluding: excluding)
            var result = record
            var files: [ImportFile] = []
            var bytes = 0
            for item in changes where selection.contains(item.id) {
                try Task.checkCancellation()
                if let file = item.file {
                    bytes += item.bytes
                    guard bytes <= Policy.maxBatchBytes else { throw Problem("所选资料超过单批容量限制，请减少勾选。") }
                    // LibraryStore also verifies this digest inside the destination's write lock.
                    guard let digest = file.expectedDigest, try LibraryStore.importDigest(file.url) == digest else {
                        throw Settings.changed
                    }
                    files.append(file)
                    result.digests[item.id] = digest
                } else {
                    guard record.source.missing(item.id) else { throw Settings.changed }
                    result.digests.removeValue(forKey: item.id)
                }
            }
            try result.validate(for: record.target)
            // Check the local record budget before making any changes to the library.
            _ = try result.encoded()
            try record.source.verify(excluding: excluding)
            return Pending(files: files, record: result)
        }
    }

    static func scan(_ target: Target, library: Library, prior: Record?, chosen: URL? = nil,
                     excluding excluded: [URL]) throws -> Preview {
        let trace = UUID().uuidString
        Settings.log.info("Finder review started \(trace, privacy: .public)")
        do {
            try target.check(library)
            try prior?.validate(for: target)
            guard let input = chosen ?? prior?.source.url else { throw Settings.disconnected }
            let source = try Source.open(input, excluding: excluded + [library.root])
            if let prior, prior.source != source { throw Settings.disconnected }
            let record = prior ?? Record(schema: Settings.format, target: target, source: source, digests: [:])
            let summary = try ImportScan.scan([source.url])
            var present = Set<String>()
            var changes = [Change]()
            for item in summary.files {
                try Task.checkCancellation()
                let folders = Array(item.file.folders.dropFirst())
                let path = (folders + [item.id.lastPathComponent]).joined(separator: Settings.separator)
                guard item.file.folders.first == source.url.lastPathComponent,
                      item.id.path == source.path + Settings.separator + path,
                      present.insert(path).inserted else { throw Settings.changed }
                for name in folders {
                    guard try Organization.folderName(name) == name else { throw Problem("来源子目录名称不合法。") }
                }
                let digest = try LibraryStore.importDigest(item.id)
                if record.digests[path] == digest { continue }
                let file = ImportFile(url: item.id, folders: folders, expectedDigest: digest)
                let kind: Change.Kind = record.digests[path] == nil ? .added : .modified
                changes.append(Change(id: path, kind: kind, bytes: item.bytes, file: file))
            }
            for path in record.digests.keys.sorted() where !present.contains(path) {
                try Task.checkCancellation()
                if source.missing(path) {
                    changes.append(Change(id: path, kind: .removed, bytes: 0, file: nil))
                }
            }
            try source.verify(excluding: excluded + [library.root])
            Settings.log.info("Finder review complete \(trace, privacy: .public), changes \(changes.count), skipped \(summary.skipped)")
            return Preview(record: record, changes: changes, summary: summary)
        } catch {
            Settings.log.error("Finder review failed \(trace, privacy: .public)")
            throw error
        }
    }
}
