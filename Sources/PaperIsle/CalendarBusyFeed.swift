import Foundation
import AppKit
import EventKit
import Combine

/// Only a user action in capacity settings may prompt. EventKit objects stay on
/// the query thread. Nothing from an event except the time span leaves it.
enum CalendarBusyFeed {
    static let warningIcon = "calendar.badge.exclamationmark"
    static let preference = "PaperIsle.planner.includeCalendar"
    static let selectionKey = "PaperIsle.planner.calendarSelection"
    static let refresh = Notification.Name("PaperIsle.planner.refreshCalendar")
    static let delay = RunLoop.SchedulerTimeType.Stride.milliseconds(350)
    static var changes: AnyPublisher<Notification, Never> {
        NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .merge(with: NotificationCenter.default.publisher(for: refresh))
            .merge(with: NotificationCenter.default.publisher(for: .NSCalendarDayChanged))
            .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
            .debounce(for: delay, scheduler: RunLoop.main).eraseToAnyPublisher()
    }
    static var enabled: Bool { UserDefaults.standard.bool(forKey: preference) }
    static var readable: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    struct Source: Identifiable {
        let id: String
        let label: String
    }

    static var selection: [String: String] {
        guard let saved = UserDefaults.standard.dictionary(forKey: selectionKey) as? [String: String] else { return [:] }
        return saved.filter { !$0.key.isEmpty && PlaceRGB($0.value) != nil }
    }

    static func sources() -> [Source] {
        guard readable else { return [] }
        let store = EKEventStore()
        return store.calendars(for: .event).compactMap { calendar -> Source? in
            let id = calendar.calendarIdentifier, title = calendar.title
            guard !id.isEmpty else { return nil }
            let account: String? = calendar.source?.title
            let prefix = account.map { $0 + " · " } ?? ""
            return Source(id: id, label: prefix + title)
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    static func requestAccess() async throws -> Bool {
        if readable { return true }
        return try await EKEventStore().requestFullAccessToEvents()
    }

    static func span(start: Date?, end: Date?, allDay: Bool, free: Bool, cancelled: Bool,
                     declined: Bool, in range: DateInterval) -> CalendarBusySpan? {
        guard !free, !cancelled, !declined, let start, let end,
              start.timeIntervalSinceReferenceDate.isFinite, end.timeIntervalSinceReferenceDate.isFinite,
              start < end, start < range.end, end > range.start else { return nil }
        return CalendarBusySpan(start: max(start, range.start), end: min(end, range.end), isAllDay: allDay)
    }

    enum Status: Equatable, Sendable {
        case off, ready, denied, missing, partial, interrupted
        var warning: String? {
            switch self {
            case .off, .ready: nil
            case .denied: "系统日历权限不可用，容量未扣除日程。"
            case .missing: "已选日历不可用，请在每日容量设置中重新选择。"
            case .partial: "部分日历不可用，容量仅扣除可读取的日程。"
            case .interrupted: "未完成日历读取，请刷新后核对容量。"
            }
        }
        static func resolve(enabled: Bool, readable: Bool, selected: Int, available: Int) -> Self {
            guard enabled else { return .off }
            guard readable else { return .denied }
            guard selected > .zero, available > .zero else { return .missing }
            return available == selected ? .ready : .partial
        }
    }

    struct Result: Sendable {
        let status: Status
        var spans: [CalendarBusySpan] = []
    }

    static func read(_ range: DateInterval) -> [CalendarBusySpan] {
        query(range).spans
    }

    static func query(_ range: DateInterval) -> Result {
        guard enabled else { return Result(status: .off) }
        guard readable else { return Result(status: .denied) }
        guard !Task.isCancelled, range.duration.isFinite, range.duration > .zero,
              let limit = PlanPolicy.calendar.date(byAdding: .year, value: 1, to: range.start),
              range.end <= limit else { return Result(status: .interrupted) }
        let store = EKEventStore()
        let colors = selection
        let sources = store.calendars(for: .event).filter { colors[$0.calendarIdentifier] != nil }
        let status = Status.resolve(enabled: true, readable: true, selected: colors.count, available: sources.count)
        guard !sources.isEmpty else { return Result(status: status) }
        let predicate = store.predicateForEvents(withStart: range.start, end: range.end, calendars: sources)
        let result = store.events(matching: predicate).compactMap { event -> CalendarBusySpan? in
            guard let id = event.calendar?.calendarIdentifier, let color = colors[id] else { return nil }
            var value = span(start: event.startDate, end: event.endDate, allDay: event.isAllDay,
                 free: event.availability == .free, cancelled: event.status == .canceled,
                 declined: event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } == true,
                 in: range)
            value?.color = PlaceRGB(color)
            return value
        }
        guard enabled else { return Result(status: .off) }
        guard readable else { return Result(status: .denied) }
        guard colors == selection, !Task.isCancelled else { return Result(status: .interrupted) }
        return Result(status: status, spans: result)
    }
}

/// Read-only busy span input for system calendar integration (`CAL-01`).
/// Calendar meetings reduce available hours only and never enter task completion denominators.
struct CalendarBusySpan: Equatable, Sendable {
    let start: Date
    let end: Date
    let isAllDay: Bool
    var title: String? = nil
    var color: PlaceRGB? = nil
}

enum CalendarBusyEngine {
    private static let secondsPerMinute: TimeInterval = 60

    /// Return sorted, non-overlapping busy intervals clipped to `[dayStart, dayEnd)`.
    /// All-day events are excluded from hourly deduction; overlapping spans count once.
    static func clampedIntervals(
        on day: Date,
        spans: [CalendarBusySpan],
        calendar: Calendar = PlanPolicy.calendar
    ) -> [DateInterval] {
        guard !spans.isEmpty, let interval = calendar.dateInterval(of: .day, for: day) else { return [] }
        let dayStart = interval.start
        let dayEnd = interval.end
        var clipped = [DateInterval]()
        clipped.reserveCapacity(spans.count)
        for span in spans where !span.isAllDay && span.end > span.start {
            let start = max(span.start, dayStart)
            let end = min(span.end, dayEnd)
            if end > start {
                clipped.append(DateInterval(start: start, end: end))
            }
        }
        guard !clipped.isEmpty else { return [] }
        clipped.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        var merged = [DateInterval]()
        merged.reserveCapacity(clipped.count)
        for next in clipped {
            if let last = merged.last, next.start <= last.end {
                if next.end > last.end {
                    merged[merged.count - 1] = DateInterval(start: last.start, end: next.end)
                }
            } else {
                merged.append(next)
            }
        }
        return merged
    }

    static func meetingMinutes(
        on day: Date,
        spans: [CalendarBusySpan],
        calendar: Calendar = PlanPolicy.calendar
    ) -> Int {
        let intervals = clampedIntervals(on: day, spans: spans, calendar: calendar)
        guard !intervals.isEmpty else { return .zero }
        let totalSeconds = intervals.reduce(TimeInterval.zero) { $0 + $1.duration }
        let minutes = Int((totalSeconds / secondsPerMinute).rounded())
        return min(PlanClock.minutesPerDay, max(.zero, minutes))
    }

    /// Adjacent intervals (`a.end == b.start`) are not a conflict.
    static func overlaps(_ a: DateInterval, _ b: DateInterval) -> Bool {
        a.start < b.end && b.start < a.end
    }
}
