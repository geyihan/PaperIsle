import Foundation
import IsleCore

/// A search works on one normalized editor draft. The complete task is
/// excluded from the occupied set. Its other parts are charged exactly once
/// below, and bound the move so the linked first part cannot change identity.
struct SegmentReschedulePlan {
    private enum Rule {
        static let unavailable = Problem("只能调整当前范围内可执行的未完成分段。")
        static let pinned = Problem("这段排期已固定，请先取消固定。")
        static let dependency = Problem("前置任务未完成，暂时不能改期。")
    }

    static let stale = Problem("建议时段已失效，请重新查找空档或手动调整。")
    let lags: GanttLagArchive.Snapshot
    private let now: Date
    private let zone = TimeZone.current
    private let parts: [PlanSchedulePart]
    private let settings: PlanCapacitySettings
    private let catalog: OmniCatalog?
    private let occupied: [PlanItem]
    private let bounds: SmartSlotPlan.Window
    private let reserved: [Date: Int]

    init(original: PlanItem, parts: [PlanSchedulePart], version: UUID, now: Date,
         items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences,
         dependencies: [PlanDependency], archive: GanttLagArchive) throws {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        try original.validate()
        try preferences.validate()
        guard items.count <= PlanPolicy.maxItems, dependencies.count <= PlanPolicy.maxDependencies,
              !parts.isEmpty, parts.count <= PlanSchedulePart.maximumCount else { throw PlanPolicy.invalid }
        guard original.schedulePinned != true else { throw Rule.pinned }
        let settings = preferences.effectiveCapacity
        guard PlanPartsEditorDraft.allows(original, settings: settings) else { throw Rule.unavailable }
        try PlanPartsEditorDraft.verifyZone(original)
        var draft = original
        try draft.setScheduleParts(parts)
        guard let ordered = draft.scheduleParts else { throw PlanPolicy.invalid }
        guard ordered == parts else { throw PlanPartsEditorDraft.zoneChanged }
        let index = try GanttDateBounds.Index(timeBlocks: items, catalog: catalog)
        guard index.items[original.id] == original else { throw PlanArchivePolicy.stale }
        let limits = try index.resolve(original)
        try limits.validateParts(for: draft)
        let request = SmartSlotRequest(item: original, day: now, version: version)
        let domain = DateInterval(start: now, end: PlanPolicy.latest)
        let initial = try SmartSlotPlan.limits(request, range: domain, bounds: limits, now: now)
        let board = try TaskBoardScope(items: items, catalog: catalog, version: version,
            enabled: catalog != nil, preferences: preferences, dependencies: dependencies, now: initial.start)
        guard let card = board.cards[original.reviewIdentity], card.item == original,
              GanttMove.Access(catalog: catalog, items: items).canSchedule(original) else { throw Rule.unavailable }
        guard card.action == .ready else { throw Rule.dependency }
        let lags = try archive.read(version: version, items: items, dependencies: dependencies)
        bounds = try SmartSlotPlan.constrained(initial, item: original, records: index.items, catalog: catalog,
            dependencies: dependencies, lags: lags, preferences: preferences)
        occupied = try board.occupiedTasks(excluding: original.id, items: items, catalog: catalog, preferences: preferences)
        self.lags = lags
        self.now = now
        self.catalog = catalog
        self.settings = settings
        self.parts = ordered
        reserved = ordered.reduce(into: [Date: Int]()) { $0[$1.day, default: .zero] += $1.minutes }
    }

    /// Favor the original clock and offer different days before filling the
    /// remaining choices with other times on the same day.
    func suggestions(for id: UUID, includeWeekends: Bool, calendarEnabled: Bool, anchor: PlanSchedulePart? = nil,
                     query: (DateInterval) -> CalendarBusyFeed.Result = CalendarBusyFeed.query) throws -> [PlanSchedulePart] {
        let part = try target(id)
        guard anchor == nil || anchor == part else { throw Self.stale }
        let calendar = PlanPolicy.calendar
        let first = calendar.startOfDay(for: max(now, part.day))
        guard let stop = calendar.date(byAdding: .day, value: GanttSlotPlan.horizon, to: first) else {
            throw PlanPolicy.invalid
        }
        let end = min(stop, PlanPolicy.latest)
        guard first < end else { return [] }
        let range = DateInterval(start: first, end: end)
        let plan = try availability(range: range, includeWeekends: includeWeekends,
                                    calendarEnabled: calendarEnabled, query: query)
        var window = try limits(for: part)
        if let anchor { window.start = max(window.start, try anchor.interval().start) }
        var preferred = [PlanSchedulePart](), alternatives = [PlanSchedulePart]()
        for day in plan.days {
            try Task.checkCancellation()
            guard let start = day.gaps.first?.start else { continue }
            let date = calendar.startOfDay(for: start)
            guard fits(part, on: date, in: day) else { continue }
            let choices = try Self.options(part, date: date, gaps: day.gaps, window: window)
            guard let first = choices.first else { continue }
            preferred.append(first)
            alternatives.append(contentsOf: choices.dropFirst().prefix(GanttSlotPlan.resultLimit))
            if preferred.count == GanttSlotPlan.resultLimit { break }
        }
        return Array((preferred + alternatives).prefix(GanttSlotPlan.resultLimit))
    }

    /// Confirm exact reviewed placements against the latest task set, limits
    /// and full-day budget. A change in recommendation rank is harmless.
    func recheck(_ selections: [UUID: PlanSchedulePart], calendarEnabled: Bool,
                 query: (DateInterval) -> CalendarBusyFeed.Result = CalendarBusyFeed.query) throws {
        guard !selections.isEmpty, selections.count <= parts.count else { throw Self.stale }
        for (id, expected) in selections {
            guard try target(id) == expected else { throw Self.stale }
        }
        let grouped = Dictionary(grouping: selections.values, by: \.day)
        for date in grouped.keys.sorted() {
            try Task.checkCancellation()
            guard let range = PlanPolicy.calendar.dateInterval(of: .day, for: date),
                  let selected = grouped[date] else { throw Self.stale }
            let plan = try availability(range: range, includeWeekends: true, calendarEnabled: calendarEnabled, query: query)
            guard let day = plan.days.first else { throw Self.stale }
            for part in selected {
                let span = try part.interval()
                let window = try limits(for: part)
                guard span.start >= window.start, span.end <= window.end, fits(part, on: date, in: day),
                      day.gaps.contains(where: { $0.start <= span.start && span.end <= $0.end })
                else { throw Self.stale }
            }
        }
    }

    private func target(_ id: UUID) throws -> PlanSchedulePart {
        guard zone == .current, let part = parts.first(where: { $0.id == id }) else { throw PlanArchivePolicy.stale }
        guard part.schedulePinned != true else { throw Rule.pinned }
        return part
    }

    private func availability(range: DateInterval, includeWeekends: Bool, calendarEnabled: Bool,
                              query: (DateInterval) -> CalendarBusyFeed.Result) throws -> GanttSlotPlan {
        try Task.checkCancellation()
        let feed = calendarEnabled ? query(range) : .init(status: .off)
        if calendarEnabled, feed.status != .ready { throw Problem(feed.status.warning ?? MeetingSchedule.unknown) }
        guard feed.spans.count <= GanttSlotPlan.maxEvents, feed.spans.allSatisfy({
            range.start <= $0.start && $0.start < $0.end && $0.end <= range.end
        }) else { throw Problem(MeetingSchedule.unknown) }
        return try GanttSlotPlan(range: range, now: now, settings: settings, feed: feed,
            enabled: calendarEnabled, readable: feed.status == .ready, scheduled: occupied, catalog: catalog,
            includeWeekends: includeWeekends, meetingBudget: .civilDay)
    }

    private func limits(for part: PlanSchedulePart) throws -> SmartSlotPlan.Window {
        guard let index = parts.firstIndex(where: { $0.id == part.id }) else { throw PlanPolicy.invalid }
        var window = bounds
        if index > parts.startIndex {
            window.start = max(window.start, try parts[parts.index(before: index)].interval().end)
        }
        let next = parts.index(after: index)
        if next < parts.endIndex { window.end = min(window.end, try parts[next].interval().start) }
        return window
    }

    private func fits(_ part: PlanSchedulePart, on day: Date, in availability: GanttSlotPlan.Day) -> Bool {
        // In count mode all parts on a day use one place. The source was
        // excluded, so a day emitted by GanttSlotPlan already has that place.
        let other = reserved[day, default: .zero] - (part.day == day ? part.minutes : .zero)
        return part.minutes + (settings.mode == .hours ? other : .zero) <= availability.availableMinutes
    }

    private static func options(_ part: PlanSchedulePart, date: Date, gaps: [DateInterval],
                                window: SmartSlotPlan.Window) throws -> [PlanSchedulePart] {
        let minute = GanttSlotPlan.secondsPerMinute
        let duration = TimeInterval(part.minutes) * minute
        let step = TimeInterval(DayTimelineLayout.snapMinutes) * minute
        let preferred = part.clock.exactDate(on: date)?.timeIntervalSinceReferenceDate
        var choices = [PlanSchedulePart]()
        for gap in gaps {
            try Task.checkCancellation()
            let lower = ceil(max(gap.start, window.start).timeIntervalSinceReferenceDate / minute) * minute
            let upper = floor((min(gap.end, window.end).timeIntervalSinceReferenceDate - duration) / minute) * minute
            guard lower <= upper else { continue }
            let nearest = max(lower, min(preferred ?? lower, upper))
            let offsets = Set([nearest, nearest + step, nearest - step, lower, upper])
            for offset in offsets where offset >= lower && offset <= upper {
                let start = Date(timeIntervalSinceReferenceDate: offset)
                guard let clock = PlanClock(date: start), date != part.day || clock != part.clock else { continue }
                var moved = part
                moved.day = date
                moved.clock = clock
                guard let slot = try? moved.interval(), slot.start == start else { continue }
                choices.append(moved)
            }
        }
        let anchor = part.clock.totalMinutes
        return choices.sorted {
            let a = abs($0.clock.totalMinutes - anchor), b = abs($1.clock.totalMinutes - anchor)
            return a == b ? $0.clock > $1.clock : a < b
        }
    }
}
