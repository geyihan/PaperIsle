import Foundation
import IsleCore
import os

/// Captured before the first read. The commit path checks the same grant again,
/// including after waiting for the EventKit writer or another plan operation.
struct CalendarSyncAccess: Sendable {
    let settings: @Sendable () -> CalendarBusyFeed.Settings
    let readable: @Sendable () -> Bool
    let expected: CalendarBusyFeed.Settings
    let home: URL
    let omni: ExtensionPreferences?
    let zone = TimeZone.current
    private let revoked = OSAllocatedUnfairLock(initialState: false)

    func cancel() { revoked.withLock { $0 = true } }

    func check() throws {
        try Task.checkCancellation()
        guard !revoked.withLock({ $0 }), expected.enabled, readable(), settings() == expected,
              zone == .current else { throw CalendarSyncPolicy.unavailable }
    }

    func verify() throws {
        try check()
        if let omni {
            try omni.checkOmniSettings(in: LocalArchiveFile<SettingsWriteLease>(home: home).read())
        }
    }
}

struct CalendarSyncInput: Sendable {
    let items: [PlanItem]
    let preferences: PlanPreferences
    let catalog: OmniCatalog?
    let omniEnabled: Bool
    let config: CalendarSyncConfig
    let dependencies: [PlanDependency]

    func projection() throws -> CalendarTaskProjection {
        try CalendarTaskProjection(items: items, preferences: preferences, catalog: catalog,
                                   omniEnabled: omniEnabled, config: config)
    }
}

/// The settings preview and the writer must agree on when an imported task
/// needs its old calendar event identified before a new one can be created.
struct CalendarOccurrenceHistory: Sendable {
    let taskIDs: Set<UUID>
    private let removed: [String?: [CalendarSyncLink]]
    private var unclaimedStarts = [UUID: Set<Date>]()

    init(items: [PlanItem], links: [UUID: CalendarSyncLink]) throws {
        // Clearing local copies assigns a new UUID on reimport. Never create
        // another event for the same upstream task on that evidence alone.
        let known = Set(items.map(\.id))
        taskIDs = known
        removed = Dictionary(grouping: links.values.filter {
            $0.origin == .omniFocus && !known.contains($0.taskID)
        }, by: \.sourceHash)
        // Ambiguous history can change the occurrence ID without changing the
        // task ID. A verified rollover instead hands the old occurrence to a
        // history row, which is present in the input even though it is ineligible.
        let occurrences = Set(items.map(\.reviewIdentity))
        for link in links.values where link.origin == .omniFocus &&
            known.contains(link.taskID) && !occurrences.contains(link.occurrence) {
            try Task.checkCancellation()
            unclaimedStarts[link.taskID, default: []].insert(link.interval.start)
            if let old = link.movingFrom {
                unclaimedStarts[link.taskID, default: []].insert(old.interval.start)
            }
        }
    }

    func removedLinks(for item: PlanItem) -> [CalendarSyncLink]? {
        guard !removed.isEmpty, let hash = CalendarSyncLink.sourceHash(item) else { return nil }
        return removed[hash]
    }

    func hasUnclaimedEvent(for item: PlanItem, at start: Date) -> Bool {
        unclaimedStarts[item.id]?.contains(start) == true
    }
}

/// A write owns the device lease only for one occurrence. No EventKit reference
/// crosses executors. Recheck the precise plan bytes immediately before dispatch.
struct CalendarSyncWorker: Sendable {
    typealias Snapshot = CalendarSyncStore.Snapshot
    typealias Decision = CalendarSyncDecision
    typealias Policy = CalendarSyncPolicy
    let store: CalendarSyncStore
    let events: any CalendarEventTransport
    let access: CalendarSyncAccess
    let checkPlan: @Sendable () throws -> Void
    let live: Bool
    let scheduled: Set<UUID>
    let readBusy: CalendarReceiveReview.Query

    func verifyOrigin(_ entry: Decision) throws {
        if entry.item.origin == .omniFocus {
            guard access.omni != nil, try OmniWriteCheckpoint(home: store.home).pending() == nil
            else { throw OmniWritePolicy.pending }
        }
    }

    func scan(_ input: CalendarSyncInput, snapshot: Snapshot) throws -> [Decision] {
        try verify(snapshot)
        let projection = try input.projection()
        let history = try CalendarOccurrenceHistory(items: input.items, links: snapshot.value.links)
        var result = [Decision]()
        for candidate in projection.tasks.values {
            try Task.checkCancellation()
            if snapshot.value.links[candidate.item.reviewIdentity] != nil { try access.check() }
            do {
                if snapshot.value.links[candidate.item.reviewIdentity] == nil,
                   let previous = history.removedLinks(for: candidate.item) {
                    try access.check()
                    result.append(try .restored(candidate, from: previous, catalog: input.catalog, events: events))
                    continue
                }
                if let decision = try Decision.inspect(candidate, archive: snapshot.value, events: events) {
                    // Estimates can reset during rollover. Compare the scheduled
                    // start, not the duration or the current destination calendar.
                    if decision.row.state == .create, let start = candidate.interval?.start,
                       history.hasUnclaimedEvent(for: candidate.item, at: start) {
                        result.append(.unavailable(candidate, state: .restored))
                    } else {
                        result.append(decision)
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { result.append(.unavailable(candidate)) }
        }
        try verify(snapshot)
        try CalendarReceiveReview.inspect(&result, input: input, query: readBusy, checkAccess: access.check)
        try verify(snapshot)
        return result.sorted {
            let a = $0.row.local ?? $0.row.remote, b = $1.row.local ?? $1.row.remote
            if a?.start == b?.start { return $0.row.id.uuidString < $1.row.id.uuidString }
            return (a?.start ?? .distantFuture) < (b?.start ?? .distantFuture)
        }
    }

    func verify(_ snapshot: Snapshot) throws {
        try access.verify()
        try checkPlan()
        try store.check(snapshot)
    }

    func confirmReceive(_ decision: Decision, _ snapshot: Snapshot) throws -> CalendarEventRecord {
        try verify(snapshot)
        try verifyOrigin(decision)
        guard decision.row.canUseCalendar, decision.row.state == .receive || decision.row.state == .conflict,
              let event = decision.event, let original = decision.link?.record else { throw Policy.changed }
        try CalendarTaskMove.validate(event.interval, zone: access.zone, for: decision.item)
        try CalendarReceiveReview.recheck(decision, query: readBusy)
        guard try events.lookup(original) == event else { throw Policy.changed }
        try verify(snapshot)
        return event
    }

    private func save(_ link: CalendarSyncLink, replacing snapshot: Snapshot) throws -> Snapshot {
        var archive = snapshot.value
        archive.links[link.occurrence] = link
        let next = try store.save(archive, replacing: snapshot)
        if live { CalendarMirrorIndex.publish(archive.links, scheduled: scheduled) }
        return next
    }

    /// A matching receipt can arrive either from save or from the following
    /// reconciliation. Both paths must honor a previously accepted calendar title.
    private func confirm(_ event: CalendarEventRecord, draft: CalendarEventDraft?,
                         link: inout CalendarSyncLink) throws {
        try link.adopt(event)
        if let draft, draft.retainedTitleHash == event.titleHash, draft.matches(event) {
            link.acceptedLocalTitle = draft.localTitleHash
        }
    }

    /// Only the writer of this exact revision may continue a partial batch.
    /// A paused and re-enabled configuration can have identical field values.
    struct Incomplete: Error {
        let saved: Snapshot
        let cause: any Error
    }

    func commit(_ decision: Decision, action: CalendarSyncAction?, replacing snapshot: Snapshot) throws -> Snapshot {
        try store.withExclusiveSync {
            try verify(snapshot)
            try verifyOrigin(decision)
            if action == .relink {
                var value = snapshot.value
                guard let old = decision.link, let previous = old.record,
                      let event = decision.event, try events.lookup(previous) == event,
                      value.links[decision.row.id] == nil, value.links.removeValue(forKey: old.occurrence) == old,
                      old.origin == .omniFocus, old.sourceHash == CalendarSyncLink.sourceHash(decision.item)
                else { throw Policy.changed }
                let draft = CalendarEventDraft(token: old.token, calendarID: old.calendarID, interval: old.interval,
                                               title: Policy.busyTitle)
                var restored = CalendarSyncLink(item: decision.item, draft: draft)
                try restored.adopt(previous)
                restored.acceptedLocalTitle = old.acceptedLocalTitle
                value.links[decision.row.id] = restored
                try verify(snapshot)
                try verifyOrigin(decision)
                return try store.save(value, replacing: snapshot)
            }
            guard snapshot.value.links[decision.row.id] == decision.link else { throw Policy.changed }
            if action == .detach || action == .remove || (action == nil && decision.row.state == .detached) {
                guard var link = decision.link else { throw Policy.invalid }
                if action == .remove {
                    guard let event = decision.event else { throw Policy.changed }
                    try events.remove(event) { try verify(snapshot); try verifyOrigin(decision) }
                }
                link.status = .detached
                return try save(link, replacing: snapshot)
            }
            if action == nil && decision.row.state == .current {
                guard var link = decision.link, let event = decision.event else { throw Policy.invalid }
                try confirm(event, draft: decision.draft, link: &link)
                return try save(link, replacing: snapshot)
            }
            guard var draft = decision.draft else { throw Policy.invalid }
            if action == .recreate {
                // A manual detach leaves the old appointment intact. A second
                // copy is unsafe even when the user asks to restore the link.
                if let old = decision.link?.record, try events.lookup(old) != nil { throw Policy.stillPresent }
                draft = .init(token: UUID(), calendarID: draft.calendarID, interval: draft.interval, title: draft.title)
            }
            try draft.validate()
            let create = decision.row.state == .create || action == .recreate
            guard create || decision.event != nil else { throw Policy.changed }
            let moving = !create && decision.event?.calendarID != draft.calendarID
            let staged = create || moving
            let link = staged ? CalendarSyncLink(item: decision.item, draft: draft) : decision.link
            guard var target = link else { throw Policy.invalid }
            // Persist the nonce before invoking EventKit. A crash or an ambiguous
            // outcome can only lead to verification, never a second blind create.
            if moving { target.movingFrom = decision.event }
            let pending = staged ? try save(target, replacing: snapshot) : snapshot
            do {
                let receipt = try events.save(draft, replacing: create ? nil : decision.event) {
                    try verify(pending)
                    try verifyOrigin(decision)
                }
                guard draft.matches(receipt) else { throw CalendarSyncError.ambiguous }
                try confirm(receipt, draft: draft, link: &target)
                return try save(target, replacing: pending)
            } catch CalendarSyncError.beforeWrite {
                guard staged else { throw CalendarSyncError.beforeWrite }
                let restored = try store.save(snapshot.value, replacing: pending)
                if live { CalendarMirrorIndex.publish(snapshot.value.links, scheduled: scheduled) }
                throw Incomplete(saved: restored, cause: CalendarSyncError.beforeWrite)
            } catch {
                throw Incomplete(saved: pending, cause: error)
            }
        }
    }
}

extension CalendarSyncPolicy {
    static let stillPresent = Problem("原日程仍存在，已停止重复创建。请先核对 Apple 日历中的原日程。")
    static let review = "有日程仍需核对。请刷新同步状态，未确认的写入不会重复创建。"
    static let failed = "部分日程未同步，请核对日历、排期与权限后刷新。"
    static let paused = "已暂停同步。原任务与日程保留。"
    static let prepared = "已保存写入规则。"
    static func summary(_ changed: Int, _ review: Int) -> String {
        "本次同步 \(changed) 项，需核对 \(review) 项。"
    }
}
