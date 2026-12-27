import Foundation
import EventKit
import IsleCore
import OSLog

enum MeetingPolicy {
    static let maxEvents = 512
    static let single = "single", civil = "day-", instant = "time-", delimiter = "\0"
    static let maxCalendars = 128
    static let fieldLimit = 512
    static let identifierLimit = 2048
    static let unavailable = Problem("会议不可用，请核对所选日历、读取权限和场次后重新读取。")
    static let oversized = Problem("当天日程过多，请减少所选日历。")
    static let untitled = "无标题会议"
    static let log = Logger(subsystem: Policy.subsystem, category: "meeting")
}

/// EventKit objects never leave the requesting worker. Calendar busy queries
/// continue to return anonymous spans, even while this panel is open.
struct Meeting: Identifiable, Equatable, Sendable {
    let id: String
    let start: Date
    let end: Date
    let allDay: Bool
    let title: String
    let location: String

    init(calendar: String, item: String, occurrence: Date?, recurring: Bool,
         start: Date, end: Date, allDay: Bool, title: String?, location: String?,
         zone: TimeZone = .current) throws {
        typealias Rule = MeetingPolicy
        try PlanPolicy.validateDate(start)
        try PlanPolicy.validateDate(end)
        try PlanPolicy.validateDate(occurrence)
        guard start < end, !recurring || occurrence != nil else { throw Rule.unavailable }
        for value in [calendar, item] {
            guard value.utf8.count <= Rule.identifierLimit, !value.clean.isEmpty,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { throw Rule.unavailable }
        }
        func field(_ value: String?) throws -> String {
            let text = value ?? ""
            guard text.utf8.count <= Rule.fieldLimit * MemoryLayout<Unicode.Scalar>.size,
                  text.count <= Rule.fieldLimit else { throw Rule.unavailable }
            return text.components(separatedBy: CharacterSet.controlCharacters.union(.newlines))
                .joined(separator: " ").clean
        }
        // Bind an exception to its original slot, never to its edited time or title.
        var slot = Rule.single
        if let date = occurrence {
            if allDay {
                var civil = Calendar(identifier: .gregorian)
                civil.timeZone = zone
                guard let number = civil.ordinality(of: .day, in: .era, for: date) else { throw Rule.unavailable }
                slot = Rule.civil + String(number)
            } else {
                slot = Rule.instant + String(date.timeIntervalSinceReferenceDate.bitPattern)
            }
        }
        id = LibraryFormat.sha(Data([calendar, item, slot].joined(separator: Rule.delimiter).utf8))
        self.start = start
        self.end = end
        self.allDay = allDay
        let name = try field(title)
        self.title = name.isEmpty ? Rule.untitled : name
        self.location = try field(location)
    }
}

struct MeetingRequest: Equatable, Sendable {
    // A click may outlive the grant before SwiftUI starts its task. Keep a
    // separate identity so two reads of the same day cannot satisfy each other.
    struct Ticket: Equatable, Sendable {
        let id = UUID()
        let revision: UUID?

        init(revision: UUID? = CalendarBusyFeed.revision) {
            self.revision = revision
        }
    }

    let day: DateInterval
    let zone: TimeZone
    let sources: [String: String]
    let revision: UUID?

    init(on date: Date, calendar: Calendar = PlanPolicy.calendar,
         selection: [String: String] = CalendarBusyFeed.selection,
         revision: UUID? = CalendarBusyFeed.revision) throws {
        try PlanPolicy.validateDate(date)
        // Freeze autoupdatingCurrent before building the interval. A live zone
        // would drift with system changes during a lookup.
        guard let fixed = TimeZone(identifier: calendar.timeZone.identifier) else { throw MeetingPolicy.unavailable }
        var civil = calendar
        civil.timeZone = fixed
        guard !selection.isEmpty, selection.count <= MeetingPolicy.maxCalendars,
              selection.allSatisfy({ CalendarBusyFeed.Settings.valid($0.key) && PlaceRGB($0.value) != nil }),
              let interval = civil.dateInterval(of: .day, for: date) else { throw MeetingPolicy.unavailable }
        day = interval
        zone = fixed
        sources = selection
        self.revision = revision
    }

    // Read the toggle, selection and revision together, even on worker threads.
    func check() throws {
        let current = CalendarBusyFeed.settings()
        try check(enabled: current.enabled, readable: current.enabled && CalendarBusyFeed.readable,
                  selection: current.selection, revision: current.revision)
    }

    func check(enabled: Bool = CalendarBusyFeed.enabled, readable: Bool = CalendarBusyFeed.readable,
               selection: [String: String] = CalendarBusyFeed.selection, zone: TimeZone = .current,
               revision: UUID? = CalendarBusyFeed.revision) throws {
        try Task.checkCancellation()
        guard revision == self.revision else {
            MeetingPolicy.log.debug("Rejected request after calendar preferences changed")
            throw MeetingPolicy.unavailable
        }
        guard enabled, readable, selection == sources, self.zone.identifier == zone.identifier else {
            throw MeetingPolicy.unavailable
        }
    }

    func validated(_ rows: [Meeting]) throws -> [Meeting] {
        guard rows.count <= MeetingPolicy.maxEvents else { throw MeetingPolicy.oversized }
        var seen = Set<String>()
        for row in rows {
            try Task.checkCancellation()
            guard row.start < day.end, row.end > day.start, seen.insert(row.id).inserted else {
                throw MeetingPolicy.unavailable
            }
        }
        return rows.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
    }

    func read() throws -> [Meeting] {
        try check()
        let store = EKEventStore()
        let selected = store.calendars(for: .event).filter { sources[$0.calendarIdentifier] != nil }
        guard Set(selected.map(\.calendarIdentifier)) == Set(sources.keys) else { throw MeetingPolicy.unavailable }
        try check()
        let predicate = store.predicateForEvents(withStart: day.start, end: day.end, calendars: selected)
        let mirrors = CalendarMirrorIndex.current
        let events = store.events(matching: predicate)
        try check()
        guard events.count <= MeetingPolicy.maxEvents else { throw MeetingPolicy.oversized }
        var results = [Meeting]()
        for event in events {
            try Task.checkCancellation()
            guard let calendar = event.calendar?.calendarIdentifier, sources[calendar] != nil,
                  let start = event.startDate, let end = event.endDate,
                  !mirrors.contains(url: event.url, eventID: event.calendarItemIdentifier, calendarID: calendar,
                                    start: start, end: end, standalone: CalendarBusyFeed.standalone(event)),
                  CalendarBusyFeed.span(start: start, end: end, allDay: event.isAllDay,
                    free: event.availability == .free, cancelled: event.status == .canceled,
                    declined: event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } == true,
                    in: day) != nil else { continue }
            results.append(try Meeting(calendar: calendar, item: event.calendarItemIdentifier,
                occurrence: event.occurrenceDate, recurring: event.hasRecurrenceRules || event.isDetached,
                start: start, end: end, allDay: event.isAllDay, title: event.title, location: event.location, zone: zone))
        }
        guard mirrors.revision == CalendarMirrorIndex.current.revision else { throw MeetingPolicy.unavailable }
        let page = try validated(results)
        try check()
        MeetingPolicy.log.debug("Read selected day on request")
        return page
    }
}
