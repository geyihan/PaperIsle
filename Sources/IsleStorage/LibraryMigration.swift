import Darwin
import Foundation
import IsleCore
import OSLog

enum MigrationRule {
    static let prefix = "纸屿迁移-", backup = "Backup", alternate = "Alternate"
    static let receipt = "migration.sha256"
    static let receiptFlags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY
    static let readFlags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY
    static let permissions = mode_t(S_IRUSR | S_IWUSR)
    static let mismatch = Problem("已有迁移记录与当前库不一致。请保留并移走原迁移目录，再为旧库创建新的迁移副本。")
    static let references = Problem("有手工双链无法在新格式中对应到正文。请核对原文中的链接后重新预检。")
    static let changed = Problem("知识库、迁移目录或备份已变化。请刷新后重新预检，未覆盖现有副本。")
    static let missing = Problem("未找到与此库匹配的原库和备份，无法原位回退。")
    static let swapFailed = Problem("磁盘不支持目录交换或目录正在使用。未切换，已完成的副本保留，可重新预检。")
    static let interrupted = Problem("切换后目录身份发生变化。请核对原路径和迁移目录中的两份知识库，未清理任一副本。")
    static let busy = Problem("不支持迁移此目录。请检查库的写入权限、云盘下载和未确认的文档身份。")
    static let log = Logger(subsystem: Policy.subsystem, category: "library-migration")
    static let dateTolerance: TimeInterval = 0.000_001
    static let baseDirectories = 3 // Wiki, Sources and per-document metadata.
}

/// A preview captures directory identities, never live file descriptors. Both
/// checkpoints survive quitting. Only the last, atomic exchange changes the mount.
package struct LibraryMigration: Sendable {
    typealias Rule = MigrationRule
    typealias Identity = LibraryFiles.Identity
    package enum Step: String, Sendable { case backup, convert, verify, exchange }
    package let library: Library
    package let cloud: Bool
    package let directory: URL
    package let requiredBytes: Int64
    package let originalCount: Int
    package let nextStep: Step
    package var rollback: Bool { library.markdownNative }
    package var backup: URL { directory.appending(path: Rule.backup, directoryHint: .isDirectory) }
    package var alternate: URL { directory.appending(path: Rule.alternate, directoryHint: .isDirectory) }
    private let opening: LibraryOpening
    private let parentID: Identity
    private let directoryID: Identity?
    private let archiveID: UUID?
    private let candidate: LibraryOpening?
    private let output: BackupDestination?
    private let projection: Projection?

    private struct Projection: Sendable {
        let bytes: Int
        let count: Int

        init(_ legacy: Library, usage: LibraryUsage) throws {
            let source = try LibraryFiles(publication: legacy.root)
            let manifest = try LibraryStore.migrationManifest(legacy, folder: source)
            let layout = try WikiLayout(manifest)
            var payload = usage.originalBytes
            var files = usage.originals.count + layout.folders.count + Rule.baseDirectories
            var assets = Set<String>()
            try MarkdownVolume.project(manifest, layout: layout,
                pageData: { try source.read($0, limit: Policy.maxRecord) },
                original: { try source.read($0, limit: $1) }) { data, path in
                    payload += data.count
                    files += 1
                    let parent = (path as NSString).deletingLastPathComponent
                    if parent.hasSuffix(WikiLayout.assets) { assets.insert(parent) }
                }
            try source.verifyDirectories()
            bytes = payload
            count = files + assets.count
        }

        func destination(at url: URL, outside library: Library) throws -> BackupDestination {
            try BackupDestination(at: url, outside: [library.root], payloadBytes: bytes, fileCount: count)
        }
    }

    package static func location(for library: Library) -> URL {
        library.root.deletingLastPathComponent().appending(path: Rule.prefix + library.id.uuidString, directoryHint: .isDirectory)
    }

    /// Bind a migration to its source leaf, not the machine's absolute path.
    /// This detects accidental reuse by a sibling copy with the same library ID.
    private static func receipt(in vault: URL, for source: Library, archive: UUID, creating: Bool = false) throws {
        let keys = [source.id.uuidString, source.root.lastPathComponent.precomposedStringWithCanonicalMapping, archive.uuidString]
        let bytes = Data(LibraryFormat.sha(try JSONEncoder().encode(keys)).utf8)
        let parent = try BackupDestination.openDirectory(vault)
        defer { close(parent) }
        if !creating { try MarkdownDisk(root: vault, fd: parent).requireResident(Rule.receipt) }
        let file = openat(parent, Rule.receipt, creating ? Rule.receiptFlags : Rule.readFlags, Rule.permissions)
        guard file >= 0 else { throw Rule.mismatch }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        if creating {
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        } else {
            var info = stat()
            guard fstat(file, &info) == 0, info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size == bytes.count, try handle.read(upToCount: bytes.count) == bytes else { throw Rule.mismatch }
        }
    }

    private static func folder(_ root: URL) throws -> Identity {
        let fd = try BackupDestination.openDirectory(root)
        defer { close(fd) }
        return try Identity.file(fd)
    }

    private static func existing(_ root: URL) throws -> Identity? {
        let fd = try BackupDestination.openDirectory(root.deletingLastPathComponent())
        defer { close(fd) }
        var info = stat()
        guard fstatat(fd, root.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            guard errno == ENOENT else { throw Rule.changed }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0,
              try folder(root) == Identity(info) else { throw Rule.changed }
        return Identity(info)
    }

    static func requireSame(_ lhs: Library, _ rhs: Library) throws {
        guard lhs.id == rhs.id, lhs.revision == rhs.revision, lhs.name == rhs.name,
              lhs.markdownNative == rhs.markdownNative, lhs.hierarchical == rhs.hierarchical,
              lhs.folders == rhs.folders, lhs.documents == rhs.documents,
              zip(lhs.documents, rhs.documents).allSatisfy({ $0.body.utf8.elementsEqual($1.body.utf8) })
        else { throw Rule.changed }
    }

    private static func read(_ url: URL) throws -> LibraryOpening {
        guard let value = try LibraryOpening.inspect(url), value.readOnlyReason == nil,
              value.library.pendingIdentities.isEmpty else { throw Rule.busy }
        return value
    }

    private static func validate(_ old: Library, _ native: Library) throws {
        try MigrationContent.verify(old, native)
        let dates = Dictionary(uniqueKeysWithValues: old.documents.map { ($0.id, $0.modified) })
        for doc in native.documents {
            guard let date = dates[doc.id],
                  abs(date.timeIntervalSince(doc.modified)) <= Rule.dateTolerance else { throw Rule.changed }
        }
    }

    /// No folder creation, asset download, permission change or draft write.
    package static func inspect(_ library: Library) throws -> Self {
        try Task.checkCancellation()
        let parent = library.root.deletingLastPathComponent()
        let parentID = try folder(parent)
        let live = try read(library.root)
        try requireSame(library, live.library)
        let directory = location(for: library)
        guard live.directory.volume == parentID.volume, directory != library.root else { throw Rule.busy }
        let folderID = try existing(directory)
        let alternate = directory.appending(path: Rule.alternate, directoryHint: .isDirectory)
        let backup = directory.appending(path: Rule.backup, directoryHint: .isDirectory)
        let archive = try folderID.map { _ in try LibraryBackup.inspect(at: backup) }
        if let archive { try receipt(in: directory, for: library, archive: archive.id) }
        var candidate: LibraryOpening?
        if folderID != nil, try existing(alternate) != nil { candidate = try read(alternate) }
        let legacy: Library
        if library.markdownNative {
            guard let candidate, !candidate.library.markdownNative, candidate.library.id == library.id,
                  archive != nil else { throw Rule.missing }
            legacy = candidate.library
        } else {
            legacy = live.library
            if let candidate {
                do { try validate(legacy, candidate.library) }
                catch is Problem { throw Rule.mismatch }
            }
        }
        if let archive {
            do { try requireSame(archive.library, legacy) }
            catch { throw Rule.mismatch }
        }
        let usage = try archive?.usage ?? LibraryStore.usage(of: legacy)
        var output: BackupDestination?
        var projection: Projection?
        var required: Int64 = .zero
        if candidate == nil {
            let estimate = try Projection(legacy, usage: usage)
            projection = estimate
            let target = try estimate.destination(at: folderID == nil ? directory : alternate, outside: legacy)
            required = target.requiredBytes
            if folderID == nil {
                let container = try LibraryBackup.destination(for: usage, documents: legacy.documents.count,
                                                              at: directory, outside: [legacy.root])
                required += container.requiredBytes
                output = container
            } else { output = target }
            try BackupDestination.requireSpace(available: target.availableBytes, required: required)
        }
        Rule.log.info("Migration preview verified, rollback \(library.markdownNative), originals \(usage.originals.count)")
        return Self(library: library, cloud: live.cloud, directory: directory, requiredBytes: required,
                    originalCount: usage.originals.count, nextStep: archive == nil ? .backup : (candidate == nil ? .convert : .verify),
                    opening: live, parentID: parentID, directoryID: folderID,
                    archiveID: archive?.id, candidate: candidate, output: output, projection: projection)
    }

    private func prepareBackup() throws -> LibraryBackup {
        guard try Self.folder(directory.deletingLastPathComponent()) == parentID,
              try Self.existing(directory) == directoryID else { throw Rule.changed }
        if let archiveID {
            let archive = try LibraryBackup.inspect(at: backup)
            guard archive.id == archiveID else { throw Rule.changed }
            return archive
        }
        guard let output, output.url == directory, !rollback else { throw Rule.changed }
        var created: UUID?
        try output.publish { stage in
            let url = stage.appending(path: Rule.backup, directoryHint: .isDirectory)
            let result = try LibraryBackup.create(library, at: url, sourceDigest: opening.digest)
            try Self.requireSame(library, result.library)
            try Self.receipt(in: stage, for: library, archive: result.id, creating: true)
            created = result.id
        }
        let archive = try LibraryBackup.inspect(at: backup)
        guard archive.id == created else { throw Rule.changed }
        return archive
    }

    /// The caller must recheck local drafts and revoke all grants for the library
    /// under the app's write gate. Any failure vetoes the exchange.
    package func run(progress: @Sendable (Step) -> Void = { _ in },
                     beforeSwitch: () throws -> Void) throws -> Library {
        let trace = UUID().uuidString
        func report(_ step: Step) {
            Rule.log.info("Migration \(trace, privacy: .public) phase \(step.rawValue, privacy: .public)")
            progress(step)
        }
        do {
            try Task.checkCancellation()
            let live = try opening.confirmed(writable: true)
            try Self.requireSame(library, live.library)
            if archiveID == nil { report(.backup) }
            let archive = try prepareBackup()
            try Self.receipt(in: directory, for: library, archive: archive.id)
            let vaultID = try Self.folder(directory)
            if let directoryID, directoryID != vaultID { throw Rule.changed }
            if !rollback { try Self.requireSame(archive.library, library) }
            if candidate == nil {
                report(.convert)
                guard !rollback, let projection else { throw Rule.changed }
                let target = try projection.destination(at: alternate, outside: library)
                if directoryID != nil { try output?.verifySameLocation(as: target) }
                try target.publish { stage in
                    try LibraryStore.stageMigration(archive.library, at: stage)
                    try Self.validate(archive.library, LibraryStore.load(at: stage))
                }
            }
            report(.verify)
            let next = try candidate?.confirmed(writable: true) ?? Self.read(alternate)
            guard next.library.id == library.id, next.library.markdownNative != rollback,
                  next.directory != live.directory, next.directory.volume == parentID.volume else { throw Rule.changed }
            if rollback { try Self.requireSame(archive.library, next.library) }
            else { try Self.validate(archive.library, next.library) }
            report(.exchange)
            let result = try exchange(next, archive: archive, vaultID: vaultID, beforeSwitch: beforeSwitch)
            Rule.log.info("Migration \(trace, privacy: .public) switched")
            return result
        } catch {
            Rule.log.error("Migration \(trace, privacy: .public) stopped")
            throw error
        }
    }

    private func exchange(_ next: LibraryOpening, archive: LibraryBackup, vaultID: Identity,
                          beforeSwitch: () throws -> Void) throws -> Library {
        let parentURL = library.root.deletingLastPathComponent()
        let parent = try BackupDestination.openDirectory(parentURL)
        defer { close(parent) }
        let vault = try BackupDestination.openDirectory(directory)
        defer { close(vault) }
        let name = library.root.lastPathComponent
        func checkParents() throws {
            guard try Identity.file(parent) == parentID, try Identity.file(vault) == vaultID,
                  try Self.folder(parentURL) == parentID,
                  vaultID.matches(parent, name: directory.lastPathComponent) else { throw Rule.changed }
        }
        try checkParents()
        let active = try LibraryFiles(publication: library.root, updating: opening.directory)
        let peer = try LibraryFiles(publication: alternate, updating: next.directory)
        func verified(_ files: LibraryFiles, _ preview: LibraryOpening) throws -> Library {
            let result = try LibraryStore.inspectOpening(files, at: preview.library.root) { _, data in
                guard LibraryFormat.sha(data) == preview.digest else { throw Rule.changed }
            }
            guard !files.interrupted else { throw Rule.busy }
            try Self.requireSame(preview.library, result)
            return result
        }
        return try withExtendedLifetime((active, peer)) {
            try active.verifyDirectories()
            try peer.verifyDirectories()
            try checkParents()
            try Task.checkCancellation()
            try beforeSwitch()
            let finalArchive = try LibraryBackup.inspect(at: backup)
            guard finalArchive.id == archive.id else { throw Rule.changed }
            try Self.requireSame(archive.library, finalArchive.library)
            try Self.receipt(in: directory, for: library, archive: archive.id)
            let target = try verified(peer, next)
            _ = try verified(active, opening)
            try active.verifyDirectories()
            try peer.verifyDirectories()
            try checkParents()
            try Task.checkCancellation()
            // This is the only commit point. No destructive fallback, no
            // cancellation or cleanup of either directory after success.
            guard renameatx_np(parent, name, vault, Rule.alternate, UInt32(RENAME_SWAP)) == 0
            else { throw Rule.swapFailed }
            guard next.directory.matches(parent, name: name),
                  opening.directory.matches(vault, name: Rule.alternate),
                  (try? Self.folder(library.root)) == next.directory,
                  (try? Self.folder(alternate)) == opening.directory else { throw Rule.interrupted }
            return Library(id: target.id, name: target.name, revision: target.revision, root: library.root,
                           documents: target.documents, folders: target.folders, hierarchical: target.hierarchical,
                           markdownNative: target.markdownNative, pendingIdentities: target.pendingIdentities,
                           missingReferences: target.missingReferences)
        }
    }
}
