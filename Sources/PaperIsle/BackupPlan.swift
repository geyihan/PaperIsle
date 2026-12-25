import Foundation
import Darwin
import IsleCore
import IsleStorage
import OSLog

enum BackupAction: String, CaseIterable, Sendable {
    case create = "创建备份"
    case restore = "校验与恢复"

    private enum Policy {
        static let backups = "LibraryBackups"
        static let restored = "RestoredLibraries"
        static let stamp = "yyyyMMdd-HHmmss"
        static let locale = Locale(identifier: "en_US_POSIX")
        static let suffixLength = 8
        static let titleLength = 32
        static let separator = "-"
    }

    var container: String { self == .create ? Policy.backups : Policy.restored }
    var prefix: String { (self == .create ? "纸屿备份" : "纸屿恢复") + Policy.separator }

    /// Library titles never become paths. Use just a bounded set of letters and digits
    /// in a generated, single-component name, with a fresh suffix even within one second.
    func filename(for library: Library, at date: Date = Date(), nonce: UUID = UUID()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Policy.locale
        formatter.dateFormat = Policy.stamp
        let stem = library.name.unicodeScalars.filter(CharacterSet.alphanumerics.contains).prefix(Policy.titleLength)
        let title = String(String.UnicodeScalarView(stem))
        let pieces = [formatter.string(from: date), title, String(nonce.uuidString.prefix(Policy.suffixLength))]
        return prefix + pieces.filter { !$0.isEmpty }.joined(separator: Policy.separator)
    }
}

enum BackupLocal {
    private enum Limits {
        static let maxMenuEntries = 40
        static let maxScanned = 2_000
        static let permissions = mode_t(S_IRWXU)
        static let inaccessible = Problem("本机备份目录不可用，请选择其他位置。")
    }

    static func folder(_ action: BackupAction, at home: URL = Desktop.home) throws -> URL {
        let descriptor = try BackupDestination.openDirectory(home)
        defer { close(descriptor) }
        let name = action.container
        guard mkdirat(descriptor, name, Limits.permissions) == 0 || errno == EEXIST else {
            throw Limits.inaccessible
        }
        let root = home.appending(path: name, directoryHint: .isDirectory)
        let child = try BackupDestination.openDirectory(root)
        defer { close(child) }
        var found = stat(), actual = stat()
        guard fstatat(descriptor, name, &found, AT_SYMLINK_NOFOLLOW) == 0, fstat(child, &actual) == 0,
              found.st_dev == actual.st_dev, found.st_ino == actual.st_ino,
              actual.st_uid == geteuid(), actual.st_mode & S_IFMT == S_IFDIR else { throw Limits.inaccessible }
        return root
    }

    /// A menu entry is only a pointer to a candidate. The archive is inspected
    /// in full after selection. Do not walk into untrusted directories.
    static func recent(at home: URL = Desktop.home) throws -> [URL] {
        let root = home.appending(path: BackupAction.create.container, directoryHint: .isDirectory)
        let parent = try BackupDestination.openDirectory(home)
        defer { close(parent) }
        var info = stat()
        if fstatat(parent, BackupAction.create.container, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw Limits.inaccessible }
            return []
        }
        let file = try BackupDestination.openDirectory(root)
        guard let stream = fdopendir(file) else { close(file); throw Limits.inaccessible }
        defer { closedir(stream) }
        var names = [String]()
        var checked = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let pointer = readdir(stream) else {
                guard errno == 0 else { throw Limits.inaccessible }
                break
            }
            checked += 1
            guard checked <= Limits.maxScanned else {
                throw Problem("备份目录条目过多，请手动选择备份文件夹。")
            }
            var row = pointer.pointee
            let size = Int(row.d_namlen)
            guard size > 0, size < MemoryLayout.size(ofValue: row.d_name),
                  let name = withUnsafeBytes(of: &row.d_name, { String(bytes: $0.prefix(size), encoding: .utf8) }),
                  name.hasPrefix(BackupAction.create.prefix),
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  fstatat(file, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            names.append(name)
        }
        return names.sorted(by: >).prefix(Limits.maxMenuEntries).map {
            root.appending(path: $0, directoryHint: .isDirectory)
        }
    }
}

struct BackupSource: Equatable, Sendable {
    struct Snapshot: Equatable, Sendable {
        let mount: Mount
        let revision: UUID
        init(_ shelf: Shelf) { mount = shelf.mount; revision = shelf.library.revision }
    }

    let action: BackupAction
    let selected: UUID?
    let archive: URL?
    let snapshots: [Snapshot]
    let token: UUID

    init(_ action: BackupAction, selected: UUID?, archive: URL?, shelves: [Shelf], token: UUID = UUID()) {
        self.action = action
        self.selected = action == .create ? selected : nil
        self.archive = action == .restore ? archive : nil
        snapshots = shelves.map(Snapshot.init)
        self.token = token
    }

    func check(_ shelves: [Shelf]) throws {
        guard snapshots == shelves.map(Snapshot.init), Set(shelves.map(\.id)).count == shelves.count,
              shelves.count <= Desktop.maxMounts + AccessMode.builtInCount else { throw BackupPlan.stale }
    }
}

private extension AccessMode {
    static let builtInCount = [AccessMode.local, .example].count
}

/// The comparison uses the current, already loaded snapshot. A disconnected or
/// damaged original must not prevent recovery into an unrelated new folder.
struct BackupPreview: Identifiable, Sendable {
    let id = UUID()
    let source: BackupSource
    let library: Library
    let usage: LibraryUsage
    let sourceDigest: String?
    let archive: LibraryBackup?
    let comparison: BackupComparison?

    init(_ input: BackupSource, shelves: [Shelf]) throws {
        try input.check(shelves)
        try Task.checkCancellation()
        source = input
        switch input.action {
        case .create:
            guard let selected = input.selected, let shelf = shelves.first(where: { $0.id == selected }) else {
                throw Problem("请选择一个已加载的知识库。")
            }
            let checked = try LibraryStore.inspectBackupSource(shelf.library)
            library = shelf.library
            usage = checked.usage
            sourceDigest = checked.digest
            archive = nil
            comparison = nil
        case .restore:
            guard let root = input.archive else { throw Problem("请选择包含备份记录的外层文件夹。") }
            let backup = try LibraryBackup.inspect(at: root)
            library = backup.library
            usage = backup.usage
            sourceDigest = nil
            archive = backup
            comparison = try shelves.first { $0.id == backup.library.id }.map {
                try BackupComparison(backup: backup.library, current: $0.library)
            }
        }
    }
}

enum BackupResult: Sendable {
    case created(LibraryBackup)
    case restored(Library)

    var url: URL {
        switch self {
        case .created(let archive): return archive.root
        case .restored(let copy): return copy.root
        }
    }
}

struct BackupPlan: Sendable {
    static let stale = Problem("知识库或挂载状态已变化，请刷新后重新预览。")
    let preview: BackupPreview
    let parent: URL?
    let destination: BackupDestination

    init(_ preview: BackupPreview, parent: URL?, home: URL = Desktop.home) throws {
        try Task.checkCancellation()
        self.preview = preview
        self.parent = parent
        let action = preview.source.action
        let directory = try parent ?? BackupLocal.folder(action, at: home)
        try BackupDestination.validateDirectory(directory)
        let url = directory.appending(path: action.filename(for: preview.library), directoryHint: .isDirectory)
        let source = preview.archive?.root ?? preview.library.root
        destination = try LibraryBackup.destination(for: preview.usage, documents: preview.library.documents.count,
                                                    at: url, outside: [source] + Self.protectedRoots(preview.source))
    }

    private static func protectedRoots(_ source: BackupSource) -> [URL] {
        source.snapshots.map(\.mount.url).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func commit(shelves: [Shelf]) throws -> BackupResult {
        try Task.checkCancellation()
        try preview.source.check(shelves)
        try destination.revalidate()
        let roots = Self.protectedRoots(preview.source)
        if let archive = preview.archive {
            return .restored(try archive.restore(at: destination.url, outside: roots, expected: destination))
        }
        guard let digest = preview.sourceDigest else { throw Self.stale }
        return .created(try LibraryBackup.create(preview.library, at: destination.url, outside: roots,
                                                 expected: destination, sourceDigest: digest))
    }
}
