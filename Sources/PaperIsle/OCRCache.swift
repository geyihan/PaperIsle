import CryptoKit
import Foundation
import IsleCore
import OSLog

enum OCRCachePolicy {
    static let folder = "OCRCache"
    static let suffix = ".ocr"
    static let staging = ".ocr-"
    static let builtInShelves = 2
    static let maxFiles = Policy.maxTopics * Policy.maxFiles
    static let maxDigests = maxFiles * (Desktop.maxMounts + builtInShelves)
    static let maxScanned = maxFiles * 2
    static let maxTotal = Policy.maxIndexedText
    // Includes the envelope, page metadata and expansion of JSON escape sequences.
    static let maxFile = Policy.maxRecord * 3
    static let hex = Set("0123456789abcdef".utf8)
    static let digestLength = SHA256.byteCount * 2
    static let log = Logger(subsystem: Policy.subsystem, category: "ocr-cache")
    static let invalid = Problem("文字识别缓存记录无效，请重新识别。")
    static let full = Problem("文字识别缓存已达上限，请清理旧结果后重试。")
    static let unavailable = Problem("本机文字识别缓存不可用，请检查目录和权限。")
    static let busy = Problem("文字识别缓存正在使用中，请稍后重试。")

    static func valid(_ digest: String) -> Bool {
        digest.utf8.count == digestLength && digest.utf8.allSatisfy(hex.contains)
    }

    static func validate(_ digests: Set<String>) throws {
        guard digests.count <= maxDigests else { throw invalid }
        for digest in digests {
            try Task.checkCancellation()
            guard valid(digest) else { throw invalid }
        }
    }
}

private typealias Limits = OCRCachePolicy

/// A versioned, canonical envelope binds the recognized text to the exact source digest.
/// The cache stores neither a library path nor a source filename.
private struct OCRCacheEnvelope: Codable {
    private struct Payload: Codable {
        let version: Int
        let record: OCRRecord
    }
    private let payload: Payload
    private let checksum: String

    static func encode(_ record: OCRRecord) throws -> Data {
        try record.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = Payload(version: OCRRecord.version, record: record)
        let checksum = Data(SHA256.hash(data: try encoder.encode(payload))).base64EncodedString()
        let bytes = try encoder.encode(Self(payload: payload, checksum: checksum))
        guard bytes.count <= Limits.maxFile else { throw Limits.full }
        return bytes
    }

    static func decode(_ bytes: Data, for digest: String) throws -> OCRRecord {
        let item = try JSONDecoder().decode(Self.self, from: bytes)
        guard item.payload.version == OCRRecord.version, item.payload.record.digest == digest,
              try encode(item.payload.record) == bytes else { throw Limits.invalid }
        return item.payload.record
    }
}

/// Cache records are independent. A completed page set replaces only its own file.
/// The actor serializes jobs from this app. OCRCacheDirectory also locks across processes.
actor OCRCache {
    private let home: URL
    private var inventory: OCRCacheDirectory.Inventory?

    init(home: URL = Desktop.home) { self.home = home }

    /// The retention set spans every currently loaded library, including read-only mounts.
    /// Keep at most one record per distinct original. Invalid entries become misses.
    func load(retaining digests: Set<String>) throws -> [String: OCRRecord] {
        try perform(.load) {
            try Limits.validate(digests)
            inventory = nil
            guard let folder = try OCRCacheDirectory(home: home, create: false) else { return [:] }
            let entries = try folder.scan()
            var result = [String: OCRRecord]()
            var stale = [OCRCacheDirectory.File]()
            var total = 0
            var inspected = 0
            for file in entries {
                try Task.checkCancellation()
                guard let digest = file.digest, digests.contains(digest), file.isPrivate,
                      file.bytes > 0, file.bytes <= Limits.maxFile else {
                    stale.append(file)
                    continue
                }
                // Corrupt records still consume the read budget. A directory full of
                // large invalid files must not make launch scan unbounded input.
                guard result.count < Limits.maxFiles, file.bytes <= Limits.maxTotal - inspected else {
                    throw Limits.full
                }
                inspected += file.bytes
                let bytes = try folder.read(file)
                do {
                    let record = try OCRCacheEnvelope.decode(bytes, for: digest)
                    result[digest] = record
                    total += file.bytes
                } catch {
                    stale.append(file)
                }
            }
            try Task.checkCancellation()
            try folder.remove(stale)
            inventory = try folder.inventory(bytes: total, count: result.count)
            Limits.log.info("OCR cache loaded \(result.count, privacy: .public), discarded \(stale.count, privacy: .public)")
            return result
        }
    }

    func store(_ record: OCRRecord) throws {
        try perform(.store) {
            let bytes = try OCRCacheEnvelope.encode(record)
            try Task.checkCancellation()
            guard let folder = try OCRCacheDirectory(home: home, create: true) else { throw Limits.unavailable }
            let name = record.digest + Limits.suffix
            let prior = try folder.file(name)
            let budget = try folder.budget(inventory, replacing: prior, with: bytes.count)
            try folder.publish(bytes, name: name, replacing: prior)
            inventory = try folder.inventory(bytes: budget.bytes, count: budget.count)
        }
    }

    func remove(_ digests: Set<String>) throws {
        try perform(.remove) {
            try Limits.validate(digests)
            guard !digests.isEmpty, let folder = try OCRCacheDirectory(home: home, create: false) else { return }
            let targets = try digests.compactMap { digest in
                try Task.checkCancellation()
                return try folder.file(digest + Limits.suffix)
            }
            inventory = nil
            try folder.remove(targets)
        }
    }

    func clear() throws {
        try perform(.clear) {
            inventory = nil
            guard let folder = try OCRCacheDirectory(home: home, create: false) else { return }
            try folder.remove(folder.scan(rejectUnsafe: true))
        }
    }

    private enum Operation: String { case load, store, remove, clear }

    private func perform<T>(_ operation: Operation, _ action: () throws -> T) throws -> T {
        let trace = UUID().uuidString
        Limits.log.debug("OCR cache \(operation.rawValue, privacy: .public) start \(trace, privacy: .public)")
        do {
            try Task.checkCancellation()
            let result = try action()
            Limits.log.debug("OCR cache completed \(trace, privacy: .public)")
            return result
        } catch is CancellationError {
            inventory = nil
            Limits.log.info("OCR cache cancelled \(trace, privacy: .public)")
            throw CancellationError()
        } catch {
            inventory = nil
            Limits.log.error("OCR cache stopped \(trace, privacy: .public)")
            throw error as? Problem ?? Limits.unavailable
        }
    }
}
