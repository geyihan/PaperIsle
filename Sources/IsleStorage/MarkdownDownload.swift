import Darwin
import Foundation
import IsleCore
import OSLog

extension LibraryStore {
    /// This explicit user action is the only download path for a mounted
    /// Markdown library. A true result means wait for delivery, then rescan.
    package static func requestMarkdownDownload(at root: URL, expectedID: UUID? = nil) throws -> Bool {
        try LibraryFiles.inspectRoot(root) { fd in
            try MarkdownDownload().request(root: root, fd: fd, expectedID: expectedID)
        }
    }
}

/// One synchronous pass. Nothing is queued by a regular library open, an
/// event listener, a grant check or a cancelled preview.
final class MarkdownDownload {
    typealias Rule = MarkdownDisk.Rule
    struct Waiting: Error {}

    struct Status {
        let cloud: Bool
        let conflict: Bool?
        let state: URLUbiquitousItemDownloadingStatus?

        var ready: Bool {
            MarkdownDisk.ready(ubiquitous: cloud, conflict: conflict, status: state)
        }

        func canDownload(placeholder: Bool, dataless: Bool) -> Bool {
            guard cloud, conflict == false else { return false }
            return placeholder || dataless || state == .notDownloaded || state == .downloaded
        }
    }

    struct Service {
        let inspect: (URL) throws -> Status
        let start: (URL) throws -> Void

        static var system: Service {
            Service(inspect: { url in
                guard let keys = try? url.resourceValues(forKeys: Rule.cloudKeys) else { throw Rule.incomplete }
                // Some non-cloud APFS volumes omit isUbiquitousItem.
                return Status(cloud: keys.isUbiquitousItem ?? FileManager.default.isUbiquitousItem(at: url),
                              conflict: keys.ubiquitousItemHasUnresolvedConflicts,
                              state: keys.ubiquitousItemDownloadingStatus)
            }, start: { url in
                do { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
                catch { throw Rule.incomplete }
            })
        }
    }

    private struct Item {
        let path: String
        let info: stat
        let placeholder: Bool
    }

    let service: Service
    private var targets = [Item]()
    private var bytes = 0
    var pending: Bool { !targets.isEmpty }

    init(service: Service = .system) { self.service = service }

    /// Decode only the OS placeholder convention, never an arbitrary suffix.
    /// The real path remains the one stat'ed in the locked parent directory.
    static func logicalName(_ name: String) throws -> String {
        guard name.lowercased().hasSuffix(Rule.placeholder) else { return name }
        guard name.hasPrefix(Rule.dot), name.hasSuffix(Rule.placeholder),
              name.utf8.count <= Int(NAME_MAX) else { throw Rule.incomplete }
        return String(name.dropFirst().dropLast(Rule.placeholder.count))
    }

    /// Sources and picture folders aren't enumerated. Never let a direct lookup
    /// select one side of a concurrent delivery or a legacy placeholder conflict.
    static func requireSingleName(_ path: String, placeholder: Bool, in parent: Int32) throws {
        let name = (path as NSString).lastPathComponent
        let twin = try placeholder ? logicalName(name) : Rule.dot + name + Rule.placeholder
        guard twin.utf8.count <= Int(NAME_MAX) else { return }
        let base = (path as NSString).deletingLastPathComponent
        let sibling = base.isEmpty ? twin : base + Rule.separator + twin
        var info = stat()
        guard fstatat(parent, sibling, &info, AT_SYMLINK_NOFOLLOW_ANY) != .zero, errno == ENOENT else {
            Policy.logger.warning("Ambiguous Markdown placeholder during cloud check")
            throw Rule.incomplete
        }
    }

    func enqueue(_ path: String, info: stat, placeholder: Bool) throws {
        guard path.utf8.count < Int(PATH_MAX), info.st_size >= .zero, info.st_size <= Policy.maxBytes else {
            throw Rule.limit
        }
        guard targets.count < Policy.maxBatchFiles, bytes + Int(info.st_size) <= Policy.maxBatchBytes
        else { return }
        targets.append(Item(path: path, info: info, placeholder: placeholder))
        bytes += Int(info.st_size)
    }

    func request(root: URL, fd: Int32, expectedID: UUID? = nil, allowLegacy: Bool = false) throws -> Bool {
        try Task.checkCancellation()
        guard !pending, flock(fd, LOCK_SH | LOCK_NB) == .zero else { throw LibraryFormat.changed }
        defer { _ = flock(fd, LOCK_UN) }
        let identity = try LibraryFiles.Identity.file(fd)
        var disk = MarkdownDisk(root: root, fd: fd)
        disk.downloads = self
        var markerBytes: Data?
        do {
            let bytes = try disk.read(Policy.manifest, limit: Policy.maxManifest)
            guard let marker = try? JSONDecoder().decode(MarkdownPolicy.Marker.self, from: bytes),
                  marker.schema == MarkdownPolicy.schema else {
                if allowLegacy && expectedID == nil { return false }
                throw MarkdownPolicy.invalid
            }
            guard expectedID == nil || expectedID == marker.id,
                  try MarkdownPolicy.encoded(marker) == bytes else { throw MarkdownPolicy.conflict }
            try LibraryFormat.validateName(marker.name)
            markerBytes = bytes
            let library = try MarkdownVolume(disk: disk, marker: marker)
            var checked = Set<String>()
            for page in library.manifest.documents {
                for source in page.sources where checked.insert(source.path).inserted {
                    do { try disk.inspectOriginal(source) }
                    catch is Waiting { continue }
                }
            }
        } catch is Waiting {
            // An incomplete marker, tree or image dependency cannot be used
            // as a snapshot. Process only the validated names found so far.
        }
        guard pending else { return false }
        for item in targets {
            try Task.checkCancellation()
            try LibraryFiles.inspectRoot(root) { current in
                guard try LibraryFiles.Identity.file(current) == identity else { throw LibraryFormat.changed }
                try submit(item, root: root, fd: current, marker: markerBytes)
            }
        }
        Policy.logger.info("Requested iCloud Markdown files: \(self.targets.count, privacy: .public)")
        return true
    }

    private func submit(_ item: Item, root: URL, fd: Int32, marker: Data?) throws {
        func verify() throws {
            var current = stat()
            guard fstatat(fd, item.path, &current, AT_SYMLINK_NOFOLLOW_ANY) == .zero,
                  current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1,
                  LibraryFiles.Identity(current) == LibraryFiles.Identity(item.info),
                  current.st_size == item.info.st_size,
                  current.st_ctimespec.tv_sec == item.info.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == item.info.st_ctimespec.tv_nsec
            else { throw LibraryFormat.changed }
            try Self.requireSingleName(item.path, placeholder: item.placeholder, in: fd)
        }
        try verify()
        let url = root.appending(path: item.path, directoryHint: .notDirectory)
        let status = try service.inspect(url)
        // A prior request can complete synchronously and replace the marker.
        // Re-read it without queuing anything before each subsequent delivery.
        if let marker {
            let reader = MarkdownDisk(root: root, fd: fd, service: service)
            guard try reader.read(Policy.manifest, limit: Policy.maxRecord) == marker else {
                throw LibraryFormat.changed
            }
        }
        try LibraryFiles.inspectRoot(root) { rebound in
            guard try LibraryFiles.Identity.file(rebound) == LibraryFiles.Identity.file(fd)
            else { throw LibraryFormat.changed }
        }
        try verify()
        let dataless = item.info.st_flags & UInt32(SF_DATALESS) != .zero
        guard status.canDownload(placeholder: item.placeholder, dataless: dataless) else {
            throw Rule.incomplete
        }
        try Task.checkCancellation()
        try service.start(url)
    }
}
