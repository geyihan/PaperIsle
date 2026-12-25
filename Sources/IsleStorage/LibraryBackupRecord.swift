import Darwin
import Foundation
import IsleCore

/// The checksum detects accidental edits, not the identity of the archive author.
/// The format has no caller-controlled paths, filenames or optional migration fields.
struct BackupRecord: Codable, Equatable, Sendable {
    static let byteLimit = 16 * 1024
    static let metadataName = Format.metadata
    private enum Format {
        static let schema = 1
        static let payload = "Library"
        static let metadata = "backup.json"
        static let milliseconds: TimeInterval = 1_000
        static let read = O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
        static let create = O_WRONLY | O_NOFOLLOW_ANY | O_CREAT | O_EXCL | O_CLOEXEC
        static let permissions = mode_t(S_IRUSR | S_IWUSR)
        static let invalid = Problem("备份信息缺失、文件类型不安全或内容已损坏。请选择包含 \(metadata) 的备份目录。")
        static let unsupported = Problem("此备份格式不受支持，请用兼容的纸屿版本打开。")
        static let mismatch = Problem("知识库与备份记录不一致，文件可能已被替换或修改。")
        static let writeError = Problem("备份信息写入失败，请检查目标位置和可用空间。")
    }

    private struct Envelope: Codable {
        let record: BackupRecord
        let checksum: String
    }

    let schema: Int
    let id: UUID
    let libraryID: UUID
    let revision: UUID
    let manifestDigest: String
    private let timestamp: Int64
    var created: Date { Date(timeIntervalSince1970: Double(timestamp) / Format.milliseconds) }

    init(library: Library, manifest: Data) {
        schema = Format.schema
        id = UUID()
        timestamp = Int64(Date().timeIntervalSince1970 * Format.milliseconds)
        libraryID = library.id
        revision = library.revision
        manifestDigest = LibraryFormat.sha(manifest)
    }

    static func payload(in directory: URL) -> URL {
        directory.appending(path: Format.payload, directoryHint: .isDirectory)
    }

    func check(_ manifest: LibraryFormat.Manifest, _ bytes: Data) throws {
        guard manifest.folderRecovery == nil, manifest.id == libraryID,
              manifest.revision == revision, LibraryFormat.sha(bytes) == manifestDigest
        else { throw Format.mismatch }
    }

    private func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = LibraryFormat.sha(try encoder.encode(self))
        let data = try encoder.encode(Envelope(record: self, checksum: digest))
        guard data.count <= Self.byteLimit else { throw Format.invalid }
        return data
    }

    func write(to root: URL) throws {
        let bytes = try encoded()
        let directory = try BackupDestination.openDirectory(root)
        defer { close(directory) }
        let fd = openat(directory, Format.metadata, Format.create, Format.permissions)
        guard fd >= 0 else { throw Format.writeError }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
    }

    static func read(from root: URL) throws -> Self {
        let directory = try BackupDestination.openDirectory(root)
        defer { close(directory) }
        try MarkdownDisk(root: root, fd: directory).requireResident(Format.metadata)
        let fd = openat(directory, Format.metadata, Format.read)
        guard fd >= 0 else { throw Format.invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= byteLimit else { throw Format.invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try file.read(upToCount: Int(info.st_size) + 1),
              bytes.count == info.st_size,
              LibraryFiles.Identity(info).matches(directory, name: Format.metadata),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes) else { throw Format.invalid }
        let record = envelope.record
        guard record.schema == Format.schema else { throw Format.unsupported }
        // Canonical bytes cover the outer checksum as well as the record fields.
        // Reject duplicate keys, unknown fields, trailing data and noncanonical numbers.
        guard record.timestamp > 0, record.created < .distantFuture,
              LibraryFormat.validDigest(record.manifestDigest), try record.encoded() == bytes
        else { throw Format.invalid }
        return record
    }
}
