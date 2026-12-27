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
        private let home: URL
        private let directory: File.DirectoryID

        fileprivate init(home: URL) throws {
            self.home = home
            file = try File(home: home)
            directory = try file.omniDirectoryID()
            lock = try file.acquireOmniWriteLock()
        }

        func pending() throws -> Data? {
            try file.checkOmniWriteLock(lock.descriptor)
            return try OmniWriteCheckpoint.decode(file.read())
        }

        // Keep the locked descriptor alive on the automation lane. A path
        // replacement can otherwise let a peer acquire a different inode.
        func checkBeforeDispatch(_ expected: Data?) -> @Sendable () throws -> Void {
            { [home, lock, directory] in
                let current = try File(home: home)
                guard try current.omniDirectoryID() == directory else { throw Policy.unavailable }
                try current.checkOmniWriteLock(lock.descriptor)
                guard try OmniWriteCheckpoint.decode(current.read()) == expected else { throw Policy.stale }
            }
        }

        private func replace(_ data: Data, expected: Data?) throws {
            try file.exclusively {
                try file.replaceLocked(data, replacing: expected) {
                    try self.file.checkOmniWriteLock(self.lock.descriptor)
                }
            }
        }

        func reserve() throws -> Data {
            let before = try file.read()
            guard before == nil || before == Policy.ready else { throw Policy.stale }
            let token = Data(UUID().uuidString.utf8)
            try replace(token, expected: before)
            return token
        }

        func clear(_ token: Data) throws {
            // An older read-back must not clear a different write's reservation.
            guard try OmniWriteCheckpoint.decode(token) != nil else { throw Policy.stale }
            try replace(Policy.ready, expected: token)
        }
    }

    func acquire() throws -> Lease { try Lease(home: home) }
}
