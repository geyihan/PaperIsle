import Foundation
import EventKit
import IsleCore
import OSLog

/// EventKit objects are confined to one synchronous operation. The only event
/// data returned to the coordinator are the verified identity, dates and digest.
final class CalendarEventKit: CalendarEventTransport {
    private typealias Feed = CalendarBusyFeed
    private typealias Failure = CalendarSyncError
    private static let lane = NSLock()
    private static let log = CalendarSyncPolicy.log
    private static let calendarName = "日历名称"
    private static let titleField = "日程标题"

    private struct Grant {
        let settings: CalendarBusyFeed.Settings

        init() throws {
            settings = Feed.settings()
            try check()
        }

        func check() throws {
            try Task.checkCancellation()
            guard settings.enabled, settings == Feed.settings(), Feed.readable else { throw Failure.stale }
        }
    }

    /// Inspect identity before fetching even the title. Never use a title or
    /// time match to claim an unrelated event after a full calendar resync.
    struct Evidence {
        var calendarID: String?
        var eventID: String
        var marker: URL?
        var start: Date?
        var end: Date?
        var allDay: Bool
        var cancelled: Bool
        var invitation: Bool
        var series: Bool

        func record(token: UUID, calendarID target: String, eventID expected: String?,
                    title: @autoclosure () -> String?) throws -> CalendarEventRecord {
            guard calendarID == target, expected == nil || eventID == expected,
                  Feed.Settings.valid(eventID), Feed.Settings.valid(target),
                  CalendarEventMarker.token(marker) == token,
                  !allDay, !cancelled, !invitation, !series,
                  let start, let end, start < end else { throw Failure.stale }
            try PlanPolicy.validateDate(start)
            try PlanPolicy.validateDate(end)
            guard let title = title() else { throw Failure.stale }
            try PlanPolicy.check(title, CalendarEventKit.titleField, limit: CalendarSyncPolicy.maxTitle)
            let value = CalendarEventRecord(token: token, eventID: eventID, calendarID: target,
                                            interval: DateInterval(start: start, end: end),
                                            titleHash: LibraryFormat.sha(Data(title.utf8)))
            try value.validate()
            return value
        }
    }

    private static func record(_ event: EKEvent, token: UUID, calendarID: String,
                               eventID: String? = nil) throws -> CalendarEventRecord {
        let evidence = Evidence(calendarID: event.calendar?.calendarIdentifier, eventID: event.calendarItemIdentifier,
                                marker: event.url, start: event.startDate, end: event.endDate,
                                allDay: event.isAllDay, cancelled: event.status == .canceled,
                                invitation: event.hasAttendees || event.organizer?.isCurrentUser == false,
                                series: event.hasRecurrenceRules || event.isDetached)
        return try evidence.record(token: token, calendarID: calendarID, eventID: eventID, title: event.title)
    }

    private static func writable(_ value: EKCalendar) -> Bool {
        value.allowsContentModifications && !value.isSubscribed && value.allowedEntityTypes.contains(.event)
    }

    private static func calendar(_ id: String, in store: EKEventStore) throws -> EKCalendar {
        guard Feed.Settings.valid(id), let value = store.calendar(withIdentifier: id),
              value.calendarIdentifier == id, writable(value),
              let source = value.source?.sourceIdentifier, Feed.Settings.valid(source),
              store.source(withIdentifier: source)?.sourceIdentifier == source else { throw Failure.stale }
        return value
    }

    /// A truncated scan does not prove a unique match, even if the first
    /// event was the one we expected. Avoid inspecting unrelated event titles.
    struct Search<Item> {
        let token: UUID
        private var count = Int.zero
        private var candidate: Item?
        private var ambiguous = false

        init(token: UUID) { self.token = token }

        mutating func consider(_ item: Item, marker: URL?) -> Bool {
            count += 1
            if count > MeetingPolicy.maxEvents || Task.isCancelled {
                ambiguous = true
            } else if CalendarEventMarker.token(marker) == token {
                if candidate == nil { candidate = item } else { ambiguous = true }
            }
            return !ambiguous
        }

        func result() throws -> Item? {
            guard !ambiguous else { throw Failure.stale }
            return candidate
        }
    }

    /// A single bounded search serves both creation recovery and duplicate
    /// detection. Only the explicitly mapped calendar and interval are searched.
    private static func matching(token: UUID, interval: DateInterval, calendar: EKCalendar,
                                 in store: EKEventStore) throws -> EKEvent? {
        let predicate = store.predicateForEvents(withStart: interval.start, end: interval.end, calendars: [calendar])
        var search = Search<EKEvent>(token: token)
        store.enumerateEvents(matching: predicate) { event, stop in
            if !search.consider(event, marker: event.url) { stop.pointee = true }
        }
        return try search.result()
    }

    private static func linked(_ expected: CalendarEventRecord, in store: EKEventStore) throws -> EKEvent? {
        let source = try calendar(expected.calendarID, in: store)
        guard let item = store.calendarItem(withIdentifier: expected.eventID) else {
            // On an identifier reset the original slot might still contain our
            // marker. Refuse to guess whether this was a deletion or a copy.
            guard try matching(token: expected.token, interval: expected.interval,
                               calendar: source, in: store) == nil else { throw Failure.stale }
            return nil
        }
        guard let event = item as? EKEvent else { throw Failure.stale }
        return event
    }

    private static func lookup(_ expected: CalendarEventRecord, in store: EKEventStore) throws -> CalendarEventRecord? {
        defer { withExtendedLifetime(store) {} }
        guard let event = try linked(expected, in: store) else { return nil }
        return try record(event, token: expected.token, calendarID: expected.calendarID, eventID: expected.eventID)
    }

    func lookup(_ record: CalendarEventRecord) throws -> CalendarEventRecord? {
        try record.validate()
        let grant = try Grant()
        let result = try Self.lookup(record, in: EKEventStore())
        try grant.check()
        return result
    }

    func recover(token: UUID, calendarID: String, interval: DateInterval,
                 titleHash: String) throws -> CalendarEventRecord? {
        try CalendarSyncPolicy.check(interval)
        guard Feed.Settings.valid(calendarID), CalendarSyncPolicy.digest(titleHash) else { throw Failure.stale }
        let grant = try Grant()
        let store = EKEventStore()
        defer { withExtendedLifetime(store) {} }
        let source = try Self.calendar(calendarID, in: store)
        guard let event = try Self.matching(token: token, interval: interval, calendar: source, in: store) else {
            try grant.check()
            return nil
        }
        let actual = try Self.record(event, token: token, calendarID: calendarID)
        guard actual.interval == interval, actual.titleHash == titleHash else { throw Failure.stale }
        try grant.check()
        return actual
    }

    /// Any failure once EventKit may have received a commit is ambiguous. The
    /// caller must retain its pending entry until an independent read verifies it.
    private static func write<Result>(authorize: () throws -> Void,
                                      prepare: (Grant) throws -> () throws -> Result) throws -> Result {
        try lane.withLock {
            let grant: Grant
            let commit: () throws -> Result
            do {
                try authorize()
                grant = try Grant()
                commit = try prepare(grant)
                try authorize()
                try grant.check()
            } catch {
                log.warning("Calendar mutation stopped before dispatch")
                throw Failure.beforeWrite
            }
            do {
                let verified = try commit()
                try grant.check()
                log.debug("Calendar mutation verified")
                return verified
            } catch {
                log.warning("Calendar mutation unconfirmed, reconciliation required")
                throw Failure.ambiguous
            }
        }
    }

    private static func editable(_ expected: CalendarEventRecord, in store: EKEventStore) throws -> EKEvent {
        guard let event = try linked(expected, in: store), event.refresh(),
              try record(event, token: expected.token, calendarID: expected.calendarID,
                         eventID: expected.eventID) == expected else { throw Failure.stale }
        // Never reschedule an email or executable alarm through task sync.
        if event.hasAlarms {
            guard let alarms = event.alarms, alarms.allSatisfy({
                ($0.type == .display || $0.type == .audio) && $0.structuredLocation == nil
            }) else { throw Failure.stale }
        }
        return event
    }

    private static func canMoveOrRemove(_ event: EKEvent) -> Bool {
        // A structured location may carry coordinates even with no title.
        !event.hasNotes && event.structuredLocation == nil && event.location?.isEmpty != false
    }

    func save(_ draft: CalendarEventDraft, replacing expected: CalendarEventRecord?,
              authorize: () throws -> Void) throws -> CalendarEventRecord {
        try Self.write(authorize: authorize) { grant in
            try draft.validate()
            try expected?.validate()
            let store = EKEventStore()
            let target = try Self.calendar(draft.calendarID, in: store)
            let event: EKEvent
            if let expected {
                guard expected.token == draft.token else { throw Failure.stale }
                event = try Self.editable(expected, in: store)
                if draft.matches(expected) { return { expected } }
                if expected.calendarID != draft.calendarID {
                    // A target change must not copy private fields added by the user.
                    guard Self.canMoveOrRemove(event) else { throw Failure.stale }
                }
            } else {
                event = EKEvent(eventStore: store)
            }
            if expected?.calendarID != draft.calendarID {
                guard try Self.matching(token: draft.token, interval: draft.interval,
                                        calendar: target, in: store) == nil else { throw Failure.stale }
                event.calendar = target
            }
            event.url = CalendarEventMarker.url(draft.token)
            event.isAllDay = false
            event.startDate = draft.interval.start
            event.endDate = draft.interval.end
            if let retained = draft.retainedTitleHash {
                guard let expected, expected.calendarID == draft.calendarID,
                      expected.titleHash == retained else { throw Failure.stale }
            } else { event.title = draft.title }
            return {
                try store.save(event, span: .thisEvent, commit: true)
                try grant.check()
                if let expected, expected.calendarID != draft.calendarID {
                    // Moving between accounts can replace the item identifier.
                    // Both ends of a move must be reconciled before adopting it.
                    let fresh = EKEventStore()
                    defer { withExtendedLifetime(fresh) {} }
                    let old = try Self.calendar(expected.calendarID, in: fresh)
                    let new = try Self.calendar(draft.calendarID, in: fresh)
                    guard try Self.matching(token: expected.token, interval: expected.interval,
                                            calendar: old, in: fresh) == nil,
                          let moved = try Self.matching(token: draft.token, interval: draft.interval,
                                                        calendar: new, in: fresh) else { throw Failure.ambiguous }
                    let actual = try Self.record(moved, token: draft.token, calendarID: draft.calendarID)
                    guard draft.matches(actual) else { throw Failure.ambiguous }
                    return actual
                }
                let receipt = CalendarEventRecord(token: draft.token, eventID: event.calendarItemIdentifier,
                                                  calendarID: draft.calendarID, interval: draft.interval,
                                                  titleHash: draft.titleHash)
                try receipt.validate()
                guard try Self.lookup(receipt, in: EKEventStore()) == receipt else { throw Failure.ambiguous }
                return receipt
            }
        }
    }

    func remove(_ expected: CalendarEventRecord, authorize: () throws -> Void) throws {
        try Self.write(authorize: authorize) { grant in
            try expected.validate()
            let store = EKEventStore()
            let event = try Self.editable(expected, in: store)
            guard Self.canMoveOrRemove(event) else { throw Failure.stale }
            return {
                try store.remove(event, span: .thisEvent, commit: true)
                try grant.check()
                guard try Self.lookup(expected, in: EKEventStore()) == nil else { throw Failure.ambiguous }
            }
        }
    }

    func createCalendar(name: String, accountID: String, authorize: () throws -> Void) throws -> String {
        try Self.write(authorize: authorize) { grant in
            try PlanPolicy.check(name, Self.calendarName, limit: PlanPolicy.maxFacet)
            guard Feed.Settings.valid(accountID) else { throw Failure.stale }
            let store = EKEventStore()
            guard let account = store.source(withIdentifier: accountID), account.sourceIdentifier == accountID,
                  !account.isDelegate, account.sourceType != .birthdays, account.sourceType != .subscribed else {
                throw Failure.stale
            }
            let siblings = store.calendars(for: .event).filter { $0.source?.sourceIdentifier == accountID }
            let key = Organization.key(name)
            guard siblings.contains(where: Self.writable),
                  !siblings.contains(where: { Organization.key($0.title) == key }) else { throw Failure.stale }
            let calendar = EKCalendar(for: .event, eventStore: store)
            calendar.source = account
            calendar.title = name
            return {
                try store.saveCalendar(calendar, commit: true)
                try grant.check()
                let fresh = EKEventStore()
                defer { withExtendedLifetime(fresh) {} }
                let created = try Self.calendar(calendar.calendarIdentifier, in: fresh)
                guard created.source?.sourceIdentifier == accountID, created.title == name else { throw Failure.ambiguous }
                return created.calendarIdentifier
            }
        }
    }
}
