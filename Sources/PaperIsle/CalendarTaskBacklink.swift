import Foundation
import IsleCore
import OSLog

/// A calendar URL identifies one local receipt. It is never a task ID, a
/// request to contact the calendar provider, or a command to open OmniFocus.
enum CalendarTaskBacklink {
    static let unavailable = Problem("日历回链不可用。请核对任务范围、日历授权和同步关联。")
    static let busy = Problem("纸屿正在处理其他操作，暂时无法打开日历中的任务。")

    static func resolve(_ token: UUID, in snapshot: CalendarSyncStore.Snapshot, grant: UUID?,
                        items: [PlanItem], preferences: PlanPreferences,
                        catalog: OmniCatalog?, omniEnabled: Bool) throws -> PlanItem {
        // CalendarSyncStore validates unique tokens and receipt identities on read.
        let archive = snapshot.value
        guard archive.config.enabled, archive.grant == grant,
              let link = archive.links.values.first(where: { $0.token == token }),
              link.status == .linked, link.record != nil,
              archive.config.origins.contains(link.origin),
              link.origin != .omniFocus || omniEnabled else { throw unavailable }
        let page = try CalendarTaskProjection(items: items, preferences: preferences, catalog: catalog,
                                              omniEnabled: omniEnabled, config: archive.config)
        guard let row = page.tasks[link.occurrence], row.item.id == link.taskID,
              row.item.origin == link.origin, row.calendarID == link.calendarID else { throw unavailable }
        if link.origin == .omniFocus {
            guard let id = row.item.remoteID, catalog?.completionStates?[id]?.past == false,
                  ExistingTaskLink.isCurrent(id, catalog: catalog) else { throw unavailable }
        }
        return row.item
    }
}

extension Workspace {
    private var canInspectCalendarTask: Bool {
        calendarWorkspaceReady && panel == nil && errorMessage == nil && !inProgress && canSwitchEditor &&
            writingReader?.writing == nil && !editingPlan && focusSession == nil &&
            !omniWrites.busy && omniRefresh.reading == nil && !calendarSync.busy
    }

    func inspectCalendarTask(_ token: UUID,
                             settings: () -> CalendarBusyFeed.Settings = { CalendarBusyFeed.settings() },
                             readable: () -> Bool = { CalendarBusyFeed.readable }) async {
        typealias Link = CalendarTaskBacklink
        do {
            try Task.checkCancellation()
            guard canInspectCalendarTask else { throw Link.busy }
            let access = settings()
            guard access.enabled, readable() else { throw Link.unavailable }
            plans.reload()
            let stamp = MaterialReviewStamp(self, customer: nil)
            guard plans.issue == nil else { throw Link.unavailable }
            let store = CalendarSyncStore(home: files.home)
            let job = Task.detached(priority: .userInitiated) {
                [items = plans.items, preferences = plans.preferences, catalog = plans.catalog] in
                let snapshot = try store.read()
                let task = try Link.resolve(token, in: snapshot, grant: access.grant, items: items,
                                            preferences: preferences, catalog: catalog, omniEnabled: stamp.enabled)
                return (snapshot, task)
            }
            let (snapshot, item) = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                        onCancel: { job.cancel() })
            try Task.checkCancellation()
            guard canInspectCalendarTask else { throw Link.busy }
            guard stamp == MaterialReviewStamp(self, customer: nil),
                  item.origin != .omniFocus || !omniRefresh.requiresRefresh else { throw Link.unavailable }
            try stamp.checkAccess(files)
            try plans.checkRevision(stamp.version)
            if item.origin == .omniFocus { try taskLinks.checkRevision() }
            try store.check(snapshot)
            guard settings() == access, readable() else { throw Link.unavailable }
            showPlans(seed: item, inspecting: true)
            CalendarSyncPolicy.log.debug("Calendar task inspection requested")
        } catch is CancellationError {
            return
        } catch {
            CalendarSyncPolicy.log.warning("Calendar task backlink rejected")
            notify((error as? Problem)?.message == Link.busy.message ? Link.busy.message : Link.unavailable.message)
        }
    }
}
