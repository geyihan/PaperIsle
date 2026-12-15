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
                    reader: OmniPlanReader, verifyingWrite: Bool = false, links: () throws -> [TaskLink]) async throws -> Result {
        let initial = preferences()
        guard trigger.permitted(initial) else { throw ExtensionPreferences.unavailable }
        let version = store.generation
        try Task.checkCancellation()
        try store.checkRevision(version)
        Desktop.log.info("Planner import started (\(trigger.rawValue, privacy: .public))")
        let snapshot = try await reader.readSnapshot()
        try Task.checkCancellation()
        guard initial.sameOmniSettings(as: preferences()) else { throw CancellationError() }
        try store.checkRevision(version)
        let associations = try links()
        try Task.checkCancellation()
        let source: OmniSyncActivity.Source = verifyingWrite ? .verification : (trigger == .automatic ? .automatic : .manual)
        try store.mergeSnapshot(snapshot, links: associations, source: source)
        return Result(tasks: snapshot.items.count, projects: snapshot.catalog.projects.count,
                      folders: snapshot.catalog.folders.count)
    }
}
