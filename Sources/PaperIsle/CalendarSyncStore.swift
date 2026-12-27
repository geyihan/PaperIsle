import CryptoKit
import Foundation
import IsleCore
import OSLog

/// Device-only calendar mappings and event identities. They never become
/// part of the plan archive shared with the read-only MCP helper.
struct CalendarSyncStore: Sendable {
    enum Rule: LocalArchivePolicy {
        static let file = "calendar-sync.json"
        static let schema = 1
        static let maxBytes = PlanArchivePolicy.maxBytes
        static let requiresPrivateMode = true
        static let log = Logger(subsystem: Policy.subsystem, category: "calendar-sync-store")
        static let busy = Problem("另一份纸屿正在同步日历，请稍后重试。")
        static let unavailable = Problem("无法安全读写本机日历关联记录。已暂停同步，请检查文件版本和权限。")
        static let stale = Problem("日历同步设置或任务关联已变化，请重新载入。")
        static let full = Problem("本机日历关联记录达到容量上限，已停止写入。")
    }

    private typealias File = LocalArchiveFile<Rule>
    let home: URL

    struct Snapshot: Equatable, Sendable {
        let value: CalendarSyncArchive
        fileprivate let directory: LocalArchiveFile<Rule>.DirectoryID
        fileprivate let baseline: Data?
    }

    private struct Record: Codable {
        let schema: Int
        // Returning to the same settings must not revive a previous authorization.
        let revision: UUID
        let value: CalendarSyncArchive
    }

    // Hash the original record bytes. Set and dictionary iteration order can
    // differ across launches, so a re-encoded model isn't a stable checksum.
    private struct Envelope: Codable {
        let record: Data
        let digest: Data

        init(_ value: CalendarSyncArchive) throws {
            record = try JSONEncoder().encode(Record(schema: Rule.schema, revision: UUID(), value: value))
            digest = Data(SHA256.hash(data: record))
        }

        func bytes() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(self)
            guard data.count <= Rule.maxBytes else { throw Rule.full }
            return data
        }

        static func decode(_ data: Data) throws -> CalendarSyncArchive {
            let decoder = JSONDecoder()
            let envelope = try decoder.decode(Self.self, from: data)
            guard envelope.digest == Data(SHA256.hash(data: envelope.record)),
                  try envelope.bytes() == data else { throw Rule.unavailable }
            let record = try decoder.decode(Record.self, from: envelope.record)
            guard record.schema == Rule.schema else { throw Rule.unavailable }
            try record.value.validate()
            return record.value
        }
    }

    func read() throws -> Snapshot {
        do {
            let file = try File(home: home)
            let bytes = try file.read()
            let value = try bytes.map(Envelope.decode) ?? CalendarSyncArchive()
            return Snapshot(value: value, directory: try file.calendarDirectoryID(), baseline: bytes)
        } catch {
            Rule.log.error("Calendar sync archive unavailable, original retained")
            throw Rule.unavailable
        }
    }

    /// A missing file in a different workspace is still a different baseline.
    func check(_ snapshot: Snapshot) throws {
        let file = try File(home: home)
        guard try file.read() == snapshot.baseline,
              try file.calendarDirectoryID() == snapshot.directory else { throw Rule.stale }
    }

    @discardableResult
    func save(_ value: CalendarSyncArchive, replacing snapshot: Snapshot) throws -> Snapshot {
        do {
            try value.validate()
            let file = try File(home: home)
            guard try file.calendarDirectoryID() == snapshot.directory else { throw Rule.stale }
            let data = try Envelope(value).bytes()
            try file.publish(data, replacing: snapshot.baseline)
            Rule.log.debug("Calendar sync archive committed")
            return Snapshot(value: value, directory: snapshot.directory, baseline: data)
        } catch {
            Rule.log.warning("Calendar sync archive write rejected")
            throw (error as? Problem) ?? Rule.unavailable
        }
    }

    func withExclusiveSync<T>(_ body: () throws -> T) throws -> T {
        try File(home: home).withCalendarLease(body)
    }
}
