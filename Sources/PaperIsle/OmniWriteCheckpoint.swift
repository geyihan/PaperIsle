import Foundation
import IsleCore

/// Reserve a write before the external command starts. Only the opaque token
/// is persisted, never the request, task name, dates, or a replayable command.
struct OmniWriteCheckpoint {
    enum Policy: LocalArchivePolicy {
        static let file = "omnifocus-write.state"
        static let lockName = file + ".lock"
        static let concurrent = Problem("另一份纸屿正在同步 OmniFocus，请稍后重试。")
        static let ready = Data("ready".utf8)
        static let maxBytes = UUID().uuidString.utf8.count
        static let unavailable = Problem("无法核对本机 OmniFocus 写入状态。请检查本机目录权限和可用空间。")
        static let stale = OmniWritePolicy.pending
    }

    private typealias File = LocalArchiveFile<Policy>
    let home: URL

    func pending() throws -> Data? { try Self.decode(File(home: home).read()) }

    private static func decode(_ data: Data?) throws -> Data? {
        guard let data, data != Policy.ready else { return nil }
        guard data.count == Policy.maxBytes, let text = String(data: data, encoding: .utf8),
              UUID(uuidString: text)?.uuidString == text else { throw Policy.unavailable }
        return data
    }

    /// A stable, separate inode is necessary: publishing the checkpoint replaces it
    /// atomically, and holding the archive directory lock would block plan commits.
    /// Release the lock when the lease ends. Never unlink the lock file.
    final class Lease {
        private let file: File
        private let lock: LocalExclusiveLock

        fileprivate init(home: URL) throws {
            file = try File(home: home)
            lock = try file.acquireOmniWriteLock()
        }

        func pending() throws -> Data? { try OmniWriteCheckpoint.decode(file.read()) }

        func reserve() throws -> Data {
            let before = try file.read()
            guard before == nil || before == Policy.ready else { throw Policy.stale }
            let token = Data(UUID().uuidString.utf8)
            try file.publish(token, replacing: before)
            return token
        }

        func clear(_ token: Data) throws {
            // An older read-back must not clear a different write's reservation.
            try file.publish(Policy.ready, replacing: token)
        }
    }

    func acquire() throws -> Lease { try Lease(home: home) }
}
