import Foundation
import IsleCore
import os

/// Only the two navigation fields are carried between visits. No delayed
/// operation is allowed to publish a cached copy of the workspace settings.
private struct VisitFields: Codable, Equatable, Sendable {
    let last: EntryKey?
    let visits: [RecentVisit]?

    init(_ state: LocalState) {
        last = state.last
        visits = state.visits
    }
}

/// Capture the fields a pending visit depends on before updating the in-memory
/// history. Full settings saves check this snapshot inside the same write lease.
private struct VisitBaseline: Decodable, Equatable, Sendable {
    let mounts: [Mount]
    let examples: Bool
    let last: EntryKey?
    let visits: [RecentVisit]?

    init(_ state: LocalState) {
        mounts = state.mounts
        examples = state.examples
        last = state.last
        visits = state.visits
    }

    func validate(_ data: Data?) throws {
        // The lease has bounded the file size. Avoid decoding large unrelated
        // library baselines on the main actor during an explicit preference save.
        let current = try data.map { try JSONDecoder().decode(Self.self, from: $0) } ?? Self(LocalState())
        guard current == self else {
            Desktop.log.warning("Settings write rejected after mounts or article history changed")
            throw SettingsWriteLease.stale
        }
    }
}

private struct VisitChange: Sendable {
    static let failed = Problem("最近访问暂未写入，已保留磁盘上的设置。")
    let url: URL
    let permission: ExtensionPreferences
    var before: VisitBaseline
    var after: VisitFields

    func save() throws {
        let home = url.deletingLastPathComponent()
        guard url == WorkspaceFiles(home: home).settings else { throw SettingsWriteLease.unavailable }
        let bytes = try LocalArchiveFile<SettingsWriteLease>(home: home).read()
        try permission.checkOmniSettings(in: bytes)
        let current = try LocalState.decodedSettings(bytes)
        guard VisitBaseline(current) == before else { throw SettingsWriteLease.stale }

        // Preserve unrelated edits, including fields from a newer app. Decode
        // the complete settings both before and after patching the two keys.
        let encoder = JSONEncoder()
        func object(_ data: Data) throws -> [String: Any] {
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw SettingsWriteLease.unavailable }
            return result
        }
        var merged = try object(bytes ?? encoder.encode(current))
        for (key, value) in try object(encoder.encode(after)) { merged[key] = value }
        let updated = try JSONSerialization.data(withJSONObject: merged)
        let verified = try LocalState.decodedSettings(updated)
        guard VisitFields(verified) == after, verified.extensions == current.extensions,
              verified.mounts == current.mounts, verified.examples == current.examples
        else { throw SettingsWriteLease.unavailable }
        try SettingsWriteLease.save(updated, to: url) { baseline in
            guard baseline == bytes else { throw SettingsWriteLease.stale }
        }
        Desktop.log.debug("Recorded coalesced article visits")
    }
}

/// Normal article clicks never wait for the settings lock or fsync. An
/// explicit settings change may join a write already in progress. Its own
/// snapshot includes the latest visits and supersedes any unstarted batch.
@MainActor
final class WorkspaceVisits {
    private enum Policy {
        static let delay = Duration.milliseconds(250)
    }

    private final class Write: Sendable {
        let change: VisitChange
        private let outcome = OSAllocatedUnfairLock(initialState: Result<Void, Problem>?.none)

        init(_ change: VisitChange) { self.change = change }

        func finish() -> Result<Void, Problem> {
            outcome.withLock { cached in
                if let cached { return cached }
                let result: Result<Void, Problem>
                do { try change.save(); result = .success(()) }
                catch {
                    Desktop.log.warning("Article visit write rejected, pending visits retained in memory")
                    result = .failure(VisitChange.failed)
                }
                cached = result
                return result
            }
        }
    }

    private var pending: VisitChange?
    private var writing: Write?
    private var scheduled: Task<Void, Never>?
    private var report: (@MainActor (Problem) -> Void)?

    func record(_ key: EntryKey, state: inout LocalState, url: URL,
                report: @escaping @MainActor (Problem) -> Void) {
        let previous = VisitBaseline(state)
        state.last = key
        state.recordVisit(key)
        self.report = report
        if pending == nil {
            pending = VisitChange(url: url, permission: state.extensions ?? ExtensionPreferences(),
                                  before: previous, after: VisitFields(state))
        } else {
            pending?.after = VisitFields(state)
        }
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: Policy.delay) } catch { return }
            await self?.deliver()
        }
    }

    func saveSettings(_ state: LocalState, replacing current: LocalState, to url: URL) throws {
        // Join any in-flight change before choosing the disk baseline. If a
        // second batch is pending its "before" already includes that change.
        // A failed save leaves the batch intact for retry or reload.
        if let writing { try writing.finish().get() }
        let expected = pending?.before ?? VisitBaseline(current)
        try state.save(to: url, checking: current.extensions ?? ExtensionPreferences(),
                       validate: expected.validate)
        reset()
    }

    func waitForIdle() async { await scheduled?.value }

    func flushForReload() async {
        scheduled?.cancel()
        await deliver()
        // A reload is also how a revoked workspace obtains the new grants.
        // Any refused write has already been reported. Never replay across it.
        reset()
    }

    private func reset() {
        scheduled?.cancel()
        scheduled = nil
        writing = nil
        pending = nil
        report = nil
    }

    private func deliver() async {
        // Another waiter may pick up the next batch while we await a write.
        // In particular, a reload must not read through an unfinished batch.
        while let active = writing { await complete(active) }
        guard let change = pending else { return }
        pending = nil
        let job = Write(change)
        writing = job
        await complete(job)
    }

    private func complete(_ job: Write) async {
        let result = await Task.detached(priority: .utility) { job.finish() }.value
        guard writing === job else { return }
        writing = nil
        if case let .failure(error) = result {
            if pending == nil { pending = job.change }
            else { pending?.before = job.change.before }
            report?(error)
        }
    }
}
