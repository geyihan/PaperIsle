import CryptoKit
import Foundation
import IsleCore
import OSLog

enum FocusJotPolicy: LocalArchivePolicy {
    static let file = ".focus-jot.json"
    static let schema = 1
    static let maxLength = PlanPolicy.maxNote
    static let maxBytes = 64 * 1024
    static let unavailable = Problem("无法安全读写本机随手记，已保留原记录。")
    static let stale = Problem("随手记已变化，未覆盖其他版本。")
    private static let field = "专注随手记"

    static func validate(_ text: String) throws {
        try PlanPolicy.check(text, field, limit: maxLength, lines: true, empty: true)
    }
}

/// Each occurrence has a separate private file. A snapshot is valid only in
/// its original home and for the exact task and occurrence that produced it.
struct FocusJotStore: Equatable, Sendable {
    private typealias Rule = FocusJotPolicy
    private typealias File = LocalArchiveFile<Rule>
    let home: URL
    let taskID: UUID
    let reviewIdentity: UUID

    var recordID: UUID {
        let key = Data((taskID.uuidString + reviewIdentity.uuidString).utf8)
        let digest = SHA256.hash(data: key)
        return UUID(uuid: digest.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
    }

    struct Snapshot: Equatable, Sendable {
        let text: String
        fileprivate let owner: FocusJotStore
        fileprivate let bytes: Data
    }

    // A new revision also distinguishes edits that restore the same text.
    // Only an explicit discard writes nil. Empty text remains an editable draft.
    private struct Record: Codable {
        let schema: Int
        let taskID: UUID
        let reviewIdentity: UUID
        let revision: UUID
        let text: String?

        private struct Envelope: Codable {
            let record: Record
            let checksum: Data
        }

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let digest = Data(SHA256.hash(data: try encoder.encode(self)))
            return try encoder.encode(Envelope(record: self, checksum: digest))
        }

        static func verified(_ bytes: Data) throws -> Self {
            let record = try JSONDecoder().decode(Envelope.self, from: bytes).record
            guard record.schema == Rule.schema,
                  try record.encoded() == bytes else { throw Rule.unavailable }
            if let text = record.text { try Rule.validate(text) }
            return record
        }

        static func decode(_ bytes: Data, for store: FocusJotStore) throws -> Self {
            let record = try verified(bytes)
            guard record.taskID == store.taskID, record.reviewIdentity == store.reviewIdentity
            else { throw Rule.unavailable }
            return record
        }
    }

    private func encode(_ text: String?) throws -> Data {
        try Record(schema: Rule.schema, taskID: taskID, reviewIdentity: reviewIdentity,
                   revision: UUID(), text: text).encoded()
    }

    private func withFile<T>(_ work: (File) throws -> T) throws -> T {
        do {
            return try work(File(home: home, record: recordID))
        } catch {
            PlanArchivePolicy.log.warning("Local focus jot operation failed, archive retained")
            throw (error as? Problem) ?? Rule.unavailable
        }
    }

    func load() throws -> Snapshot? {
        try withFile { file in
            guard let bytes = try file.read(),
                  let text = try Record.decode(bytes, for: self).text else { return nil }
            return Snapshot(text: text, owner: self, bytes: bytes)
        }
    }

    func save(_ text: String, replacing snapshot: Snapshot?) throws -> Snapshot {
        try Rule.validate(text)
        if let snapshot, snapshot.owner != self { throw Rule.stale }
        return try withFile { file in
            try file.exclusively {
                let current = try file.read()
                if let snapshot {
                    guard current == snapshot.bytes else { throw Rule.stale }
                    if text.utf8.elementsEqual(snapshot.text.utf8) { return snapshot }
                } else if let current {
                    guard try Record.decode(current, for: self).text == nil else { throw Rule.stale }
                }
                let bytes = try encode(text)
                try file.replaceLocked(bytes, replacing: current)
                PlanArchivePolicy.log.debug("Local focus jot saved")
                return Snapshot(text: text, owner: self, bytes: bytes)
            }
        }
    }

    func discard(_ snapshot: Snapshot, verify: () throws -> Void = {}) throws {
        guard snapshot.owner == self else { throw Rule.stale }
        try withFile { file in
            try file.exclusively {
                try verify()
                try file.replaceLocked(encode(nil), replacing: snapshot.bytes)
            }
            PlanArchivePolicy.log.info("Local focus jot discarded")
        }
    }

    /// The list retains a bounded sample and a digest, never all bodies. The
    /// two original IDs must reproduce the exact name observed on disk.
    struct RecoveryRow: Identifiable, Equatable, Sendable {
        let id: UUID
        let store: FocusJotStore
        let sample: String
        private let digest: Data

        init?(home: URL, recordID: UUID) throws {
            guard let bytes = try File(home: home, record: recordID).read() else { throw Rule.stale }
            let record = try Record.verified(bytes)
            let owner = FocusJotStore(home: home, taskID: record.taskID, reviewIdentity: record.reviewIdentity)
            guard owner.recordID == recordID else { throw Rule.unavailable }
            guard let text = record.text else { return nil }
            id = recordID
            store = owner
            sample = String(text.clean.unicodeScalars.prefix(Desktop.summaryLength))
            digest = Data(SHA256.hash(data: bytes))
        }

        func snapshot() throws -> Snapshot {
            guard id == store.recordID, let current = try store.load(),
                  Data(SHA256.hash(data: current.bytes)) == digest else { throw Rule.stale }
            return current
        }
    }
}
