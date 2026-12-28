import Foundation
import IsleCore
import os

/// Publish a single immutable index to grid, workload, meeting and report readers.
/// Neither a shared title nor an identical time range identifies a task event.
struct CalendarMirrorIndex: Sendable {
    private static let cache = OSAllocatedUnfairLock(initialState: Self(links: [:]))
    static var current: Self { cache.withLock { $0 } }
    let revision = UUID()
    private let active: [UUID: CalendarSyncLink]

    init(links: [UUID: CalendarSyncLink]) {
        var result = [UUID: CalendarSyncLink]()
        for link in links.values where link.status != .detached { result[link.token] = link }
        active = result
    }

    static func scheduled(_ items: [PlanItem], catalog: OmniCatalog?) -> Set<UUID> {
        Set(items.compactMap { item in
            guard !item.missing, item.status.countsAsWork, let day = item.planned,
                  DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog) != nil else { return nil }
            return item.reviewIdentity
        })
    }

    @discardableResult static func publish(_ links: [UUID: CalendarSyncLink], scheduled: Set<UUID>) -> Bool {
        let next = Self(links: links.filter { scheduled.contains($0.key) })
        return cache.withLock { prior in
            guard prior.active != next.active else { return false }
            prior = next
            return true
        }
    }

    func contains(url: URL?, eventID: String?, calendarID: String, start: Date?, end: Date?,
                  standalone: Bool = true) -> Bool {
        guard standalone, !active.isEmpty, let token = CalendarEventMarker.token(url),
              let link = active[token] else { return false }
        if let old = link.movingFrom, old.calendarID == calendarID { return old.eventID == eventID }
        guard link.calendarID == calendarID else { return false }
        if let id = link.eventID { return id == eventID }
        return link.status == .pending && start == link.interval.start && end == link.interval.end
    }
}

struct CalendarSyncDecision: Equatable, Sendable {
    typealias State = CalendarSyncRow.State
    let item: PlanItem
    let row: CalendarSyncRow
    let draft: CalendarEventDraft?
    let event: CalendarEventRecord?
    let link: CalendarSyncLink?

    // Plan and EventKit have separate revisions. Never guess a winner if both
    // changed since the last confirmed write, or if an event lost its ownership marker.
    static func inspect(_ candidate: CalendarTaskProjection.Candidate, archive: CalendarSyncArchive,
                        events: any CalendarEventTransport) throws -> Self? {
        let item = candidate.item
        let prior = archive.links[item.reviewIdentity]
        guard !item.missing, archive.config.origins.contains(item.origin),
              prior != nil || (item.isUnfinished && (candidate.interval != nil || candidate.invalidTime))
        else { return nil }
        let token = prior?.token ?? UUID()
        let slot = candidate.interval ?? (item.status == .done ? prior?.interval : nil)
        let name = archive.config.includeTitles ? item.title : CalendarSyncPolicy.busyTitle
        let title = item.status == .done ? CalendarSyncPolicy.completionPrefix + name : name
        var draft: CalendarEventDraft?
        if let slot, let target = candidate.calendarID {
            var proposal = CalendarEventDraft(token: token, calendarID: target, interval: slot, title: title)
            if let prior, prior.status == .linked, prior.calendarID == target,
               prior.acceptedLocalTitle == proposal.localTitleHash { proposal.retainedTitleHash = prior.titleHash }
            draft = proposal
        }
        func make(_ state: State, _ event: CalendarEventRecord? = nil, invalidFirstPart: Bool = false) -> Self {
            let row = CalendarSyncRow(id: item.reviewIdentity, taskID: item.id, title: item.title, origin: item.origin,
                project: item.project?.fullName, calendarID: candidate.calendarID ?? prior?.calendarID,
                local: slot, remote: event?.interval, state: state,
                canUseCalendar: item.isUnfinished && !invalidFirstPart && event?.calendarID == draft?.calendarID,
                canRecreate: item.isUnfinished && draft != nil, remoteCalendarID: event?.calendarID ?? prior?.calendarID,
                firstPartOnly: item.scheduleParts != nil, invalidFirstPart: invalidFirstPart)
            return Self(item: item, row: row, draft: draft, event: event, link: prior)
        }
        if candidate.invalidTime { return make(.invalid) }
        if let draft { try draft.validate() }
        guard let prior else { return make(draft == nil ? .unmapped : .create) }
        guard prior.taskID == item.id, prior.origin == item.origin else { return make(.unavailable) }
        if prior.status == .detached { return make(.detached) }
        guard let baseline = prior.record else {
            let recovered = try events.recover(token: prior.token, calendarID: prior.calendarID,
                                               interval: prior.interval, titleHash: prior.titleHash)
            guard let recovered, recovered.token == prior.token, recovered.calendarID == prior.calendarID,
                  recovered.interval == prior.interval, recovered.titleHash == prior.titleHash else { return make(.pending) }
            if let old = prior.movingFrom {
                guard try events.recover(token: old.token, calendarID: old.calendarID,
                    interval: old.interval, titleHash: old.titleHash) == nil else { return make(.pending) }
            }
            try recovered.validate()
            return make(.current, recovered)
        }
        guard let live = try events.lookup(baseline) else { return make(.detached) }
        try live.validate()
        guard live.token == baseline.token, live.eventID == baseline.eventID,
              live.calendarID == baseline.calendarID else { return make(.unavailable) }
        if live.titleHash != baseline.titleHash { draft?.retainedTitleHash = nil }
        guard let draft else {
            return make(slot == nil ? .unscheduled : .unmapped, live)
        }
        let localChanged = draft.interval != baseline.interval || draft.calendarID != baseline.calendarID ||
            draft.localTitleHash != (prior.acceptedLocalTitle ?? baseline.titleHash)
        if draft.matches(live) { return make(.current, live) }
        if live == baseline { return make(localChanged ? .update : .current, live) }
        if item.scheduleParts != nil, item.isUnfinished, live.interval != draft.interval {
            do {
                let move = try CalendarTaskMove(live.interval, for: item)
                _ = try move.movingFirstPart(of: item, bounds: candidate.partBounds ?? GanttDateBounds())
            } catch {
                return make(.conflict, live, invalidFirstPart: true)
            }
        }
        guard !localChanged, live.titleHash == baseline.titleHash, item.isUnfinished else { return make(.conflict, live) }
        do { try CalendarTaskMove.validate(live.interval, zone: .current, for: item) }
        catch { return make(.invalid, live) }
        return make(.receive, live)
    }

    // Restoring a cleared OmniFocus cache creates a new internal ID. Offer a
    // verified, non-recurring match for manual reattachment, never a second create.
    static func restored(_ candidate: CalendarTaskProjection.Candidate, from links: [CalendarSyncLink],
                         catalog: OmniCatalog?, events: any CalendarEventTransport) throws -> Self {
        let item = candidate.item
        let blocked = unavailable(candidate, state: .restored)
        guard let link = links.first, links.dropFirst().isEmpty, link.status == .linked,
              let expected = link.record, let id = item.remoteID, item.isUnfinished,
              let state = catalog?.completionStates?[id], !state.repeating, !state.past,
              candidate.calendarID == expected.calendarID, candidate.interval != nil,
              link.sourceHash == CalendarSyncLink.sourceHash(item),
              let live = try events.lookup(expected), live.calendarID == expected.calendarID,
              live.token == expected.token, live.eventID == expected.eventID else { return blocked }
        try live.validate()
        let row = CalendarSyncRow(id: item.reviewIdentity, taskID: item.id, title: item.title, origin: item.origin,
            project: item.project?.fullName, calendarID: candidate.calendarID, local: candidate.interval,
            remote: live.interval, state: .restored, remoteCalendarID: live.calendarID)
        return Self(item: item, row: row, draft: nil, event: live, link: link)
    }

    static func unavailable(_ candidate: CalendarTaskProjection.Candidate, state: State = .unavailable) -> Self {
        let item = candidate.item
        let row = CalendarSyncRow(id: item.reviewIdentity, taskID: item.id, title: item.title, origin: item.origin,
            project: item.project?.fullName, calendarID: candidate.calendarID, local: candidate.interval,
            remote: nil, state: state)
        return Self(item: item, row: row, draft: nil, event: nil, link: nil)
    }

    func samePreview(as other: Self) -> Bool {
        // An uncommitted draft gets a new nonce on each preview.
        row == other.row && item == other.item && event == other.event && link == other.link &&
            draft?.titleHash == other.draft?.titleHash
    }

    func allows(_ action: CalendarSyncAction) -> Bool {
        switch (action, row.state) {
        case (.useTask, .conflict), (.detach, .conflict), (.detach, .current): return true
        case (.useCalendar, .conflict): return row.canUseCalendar && item.isUnfinished && event?.calendarID == draft?.calendarID
        case (.relink, .restored): return event != nil && link?.record != nil
        case (.remove, .unscheduled): return event != nil
        case (.recreate, .detached): return item.isUnfinished && draft != nil
        default: return false
        }
    }
}
