import Foundation
import IsleCore
import OSLog

/// The planner and sync detail sheet confirm manual reads. Automatic reads
/// require a separate opt-in interval. Workspace verifies its allowed scope.
@MainActor
enum OmniPlanSync {
    enum Trigger: String {
        case manual, automatic
        func permitted(_ preferences: ExtensionPreferences) -> Bool {
            preferences.enabled.contains(.omniFocus) &&
                (self == .manual || preferences.refresh.interval != nil)
        }
    }

    struct Result {
        let tasks: Int
        let projects: Int
        let folders: Int
        var message: String { "已读取 \(folders) 个文件夹、\(projects) 个项目、\(tasks) 项任务。" }
    }

    static func run(_ trigger: Trigger, store: PlanStore, preferences: () -> ExtensionPreferences,
                    reader: OmniPlanReader, verifyingWrite: Bool = false, permit: OmniAutomation.Permit = .init(),
                    polling: OmniPollingWindow? = nil,
                    probe: () async throws -> OmniPollingHint? = { try await OmniPollingHint.probe() },
                    recheck: () throws -> Void = {}, verifyReadbackFiles: (@Sendable () throws -> Void)? = nil,
                    validateReadback: (OmniSnapshot) throws -> Void = { _ in },
                    links: () throws -> [TaskLink]) async throws -> Result {
        let initial = preferences()
        guard trigger.permitted(initial) else { throw ExtensionPreferences.unavailable }
        let version = store.generation
        try Task.checkCancellation()
        try store.checkRevision(version)
        Desktop.log.info("Planner import started (\(trigger.rawValue, privacy: .public))")
        let mayProbe = polling?.consume(version) == true
        if mayProbe, trigger == .automatic, !verifyingWrite, initial.refresh == .five,
           let catalog = store.catalog, !catalog.taskIDs.isEmpty {
            let hint = try? await permit.scoped { try await probe() }
            try Task.checkCancellation()
            guard permit.current else { throw CancellationError() }
            try recheck()
            try permit.checkSettings()
            guard initial.sameOmniSettings(as: preferences()) else { throw CancellationError() }
            try store.checkRevision(version)
            let inbox = store.items.lazy.filter { $0.origin == .omniFocus && !$0.missing && $0.project == nil }.count
            if hint?.matches(catalog, inboxCount: inbox) == true {
                Desktop.log.info("Automatic OmniFocus probe matched, next poll requires full snapshot")
                return Result(tasks: catalog.taskIDs.count, projects: catalog.projects.count, folders: catalog.folders.count)
            }
        }
        let snapshot: OmniSnapshot
        do {
            snapshot = try await permit.scoped { try await reader.readSnapshot() }
        } catch {
            // The reader deliberately sanitizes bridge errors. Distinguish a
            // revoked queued read from malformed data returned by the host.
            try Task.checkCancellation()
            try permit.checkSettings()
            throw error
        }
        // A post-read disk check may suspend. Keep all the original authority,
        // plan and snapshot checks after it and adjacent to the merge.
        if let verifyReadbackFiles {
            try await MaterialReviewPage.background(verifyReadbackFiles)
        }
        try Task.checkCancellation()
        guard permit.current else { throw CancellationError() }
        guard initial.sameOmniSettings(as: preferences()) else { throw CancellationError() }
        try store.checkRevision(version)
        // A structurally valid reply may be for a different database. Do not
        // turn a failed verification into a mass removal of local records.
        try validateReadback(snapshot)
        let associations = try links()
        try Task.checkCancellation()
        guard permit.current, initial.sameOmniSettings(as: preferences()) else { throw CancellationError() }
        let source: OmniSyncActivity.Source = verifyingWrite ? .verification : (trigger == .automatic ? .automatic : .manual)
        try permit.withMergeAccess {
            try store.mergeSnapshot(snapshot, links: associations, source: source)
        }
        if trigger == .automatic, !verifyingWrite { polling?.record(store.generation) }
        return Result(tasks: snapshot.items.count, projects: snapshot.catalog.projects.count,
                      folders: snapshot.catalog.folders.count)
    }
}
