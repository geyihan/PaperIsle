import Foundation
import IsleCore
import OSLog

/// A change on both sides and a collision in the proposed time are independent.
/// Store only clipped reservations. No other task title or event details enter the preview.
struct CalendarReceiveReview: Equatable, Sendable {
    typealias Query = @Sendable (DateInterval) -> CalendarBusyFeed.Result
    private typealias Decision = CalendarSyncDecision
    private typealias Policy = CalendarSyncPolicy

    enum Reason: Equatable, Sendable {
        case pinned, unknown, invalid
        case overlap(task: DateInterval?, incoming: DateInterval?, meetings: [DateInterval])
    }
    let reason: Reason
    let bothChanged: Bool

    private var allowsExplicitMove: Bool {
        if case .overlap = reason { return true }
        return false
    }

    private static func hold(_ entry: inout Decision, for reason: Reason) {
        let review = Self(reason: reason, bothChanged: entry.row.state == .conflict)
        entry.row.state = .conflict
        entry.row.receiveReview = review
        entry.row.canUseCalendar = entry.row.canUseCalendar && review.allowsExplicitMove
    }

    private struct Move {
        let index: Int
        let interval: DateInterval
    }

    /// Compare proposals with one another, including calendars that are write targets only.
    /// A running maximum end finds nested overlaps without enumerating every pair.
    private static func peerIntersections(_ moves: [Move]) throws -> [Int: DateInterval] {
        var result = [Int: DateInterval]()
        var longest: Move?
        for move in moves {
            try Task.checkCancellation()
            if let previous = longest, previous.interval.end > move.interval.start,
               let overlap = previous.interval.intersection(with: move.interval) {
                if result[previous.index] == nil { result[previous.index] = overlap }
                result[move.index] = overlap
            }
            if longest.map({ $0.interval.end < move.interval.end }) ?? true { longest = move }
        }
        return result
    }

    private static func meetings(in range: DateInterval, query: Query) throws -> [DateInterval]? {
        let feed = query(range)
        try Task.checkCancellation()
        guard feed.status == .ready, feed.spans.count <= GanttSlotPlan.maxEvents,
              feed.spans.allSatisfy({ range.start <= $0.start && $0.start < $0.end && $0.end <= range.end })
        else { return nil }
        // CalendarBusyFeed has already removed owned mirrors by marker and event identity.
        return CalendarBusyEngine.clampedIntervals(on: range.start, spans: feed.spans)
    }

    /// Daily busy intervals are sorted and disjoint. Bound retained evidence
    /// across the entire preview, including heavily overlapping incoming rows.
    private static func clipped(_ meetings: [DateInterval], to slot: DateInterval,
                                remaining: inout Int) -> [DateInterval]? {
        var low = meetings.startIndex, high = meetings.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if meetings[middle].end <= slot.start { low = meetings.index(after: middle) }
            else { high = middle }
        }
        let first = low
        high = meetings.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if meetings[middle].start < slot.end { low = meetings.index(after: middle) }
            else { high = middle }
        }
        guard low - first <= remaining else { return nil }
        var result = [DateInterval]()
        for meeting in meetings[first..<low] {
            guard let overlap = slot.intersection(with: meeting) else { return nil }
            result.append(overlap)
        }
        remaining -= result.count
        return result
    }

    /// Build occupancy once per snapshot. Query only the affected portions of each civil day.
    static func inspect(_ entries: inout [CalendarSyncDecision], input: CalendarSyncInput,
                        query: Query, checkAccess: () throws -> Void) throws {
        guard entries.count <= PlanPolicy.maxItems else { throw Policy.invalid }
        var moves = [Move](), changedMirrors = [Move]()
        var held = Int.zero
        var bounds: GanttDateBounds.Index?
        for index in entries.indices {
            try Task.checkCancellation()
            let entry = entries[index]
            let acceptsTime = entry.row.canUseCalendar && (entry.row.state == .receive || entry.row.state == .conflict)
            // The normal busy feed hides owned mirrors, including those we cannot
            // adopt (e.g. a first segment moved past its successor). Their verified
            // live reservations still block other incoming changes in this scan.
            var mirror: DateInterval?
            if let event = entry.event, let baseline = entry.link?.record,
               acceptsTime || event.interval != baseline.interval, event.interval != entry.row.local {
                try CalendarSyncPolicy.check(event.interval)
                mirror = event.interval
            }
            defer {
                if let mirror { changedMirrors.append(Move(index: index, interval: mirror)) }
            }
            guard acceptsTime, let interval = entry.event?.interval, interval != entry.draft?.interval else { continue }
            do {
                let move = try CalendarTaskMove(interval, for: entry.item)
                var reservation = interval
                if entry.item.scheduleParts == nil {
                    if bounds == nil { bounds = try GanttDateBounds.Index(timeBlocks: input.items, catalog: input.catalog) }
                    guard let bounds, let current = entry.draft?.interval else { throw Policy.invalid }
                    reservation = try move.projectSingleSlot(for: entry.item, current: current,
                        bounds: bounds.resolve(entry.item), catalog: input.catalog,
                        settings: input.preferences.effectiveCapacity).reservation
                }
                entries[index].row.receiveReservation = reservation
                if mirror != nil { mirror = reservation }
                moves.append(Move(index: index, interval: reservation))
            } catch is CancellationError { throw CancellationError() }
            catch {
                hold(&entries[index], for: .invalid)
                held += 1
            }
        }
        guard !moves.isEmpty else { return }
        changedMirrors.sort { left, right in
            if left.interval.start != right.interval.start { return left.interval.start < right.interval.start }
            if left.interval.end != right.interval.end { return left.interval.end < right.interval.end }
            return entries[left.index].row.id.uuidString < entries[right.index].row.id.uuidString
        }
        let peers = try peerIntersections(changedMirrors)
        moves.sort { entries[$0.index].row.id.uuidString < entries[$1.index].row.id.uuidString }
        let days = Dictionary(grouping: moves) { PlanPolicy.calendar.startOfDay(for: $0.interval.start) }
        let occupancy: PlannerOccupancy
        do {
            guard let start = moves.map(\.interval.start).min(), let end = moves.map(\.interval.end).max() else { return }
            occupancy = try PlannerOccupancy(items: input.items, preferences: input.preferences, catalog: input.catalog,
                dependencies: input.dependencies, omniEnabled: input.omniEnabled, range: DateInterval(start: start, end: end))
        } catch is CancellationError { throw CancellationError() }
        catch {
            for move in moves { hold(&entries[move.index], for: .unknown) }
            Policy.log.warning("Calendar import held because task occupancy could not be verified")
            return
        }
        var remaining = GanttSlotPlan.maxEvents
        for day in days.keys.sorted() {
            try checkAccess()
            guard let group = days[day], let start = group.map(\.interval.start).min(), let end = group.map(\.interval.end).max()
            else { throw Policy.invalid }
            let range = DateInterval(start: start, end: end)
            let busy = try meetings(in: range, query: query)
            for move in group {
                try Task.checkCancellation()
                let item = entries[move.index].item
                let reason: Reason
                if CalendarTaskMove.isPinned(item) {
                    reason = .pinned
                } else if let busy, let meetings = clipped(busy, to: move.interval, remaining: &remaining) {
                    let task = try occupancy.firstOverlap(for: move.interval, excluding: item.id)
                    let peer = peers[move.index]
                    if task == nil && peer == nil && meetings.isEmpty { continue }
                    reason = .overlap(task: task, incoming: peer, meetings: meetings)
                } else {
                    reason = .unknown
                }
                hold(&entries[move.index], for: reason)
                held += 1
            }
        }
        if held > .zero { Policy.log.notice("Calendar import held for review, rows=\(held, privacy: .public)") }
    }

    /// The worker verifies the exact plan revision and event again. No other operation
    /// in the batch can silently move into this slot because both peers were held above.
    static func recheck(_ entry: CalendarSyncDecision, query: Query) throws {
        guard let event = entry.event?.interval, event != entry.draft?.interval else { return }
        guard let slot = entry.row.receiveReservation, slot.start == event.start, slot.end >= event.end else {
            throw Policy.changed
        }
        let expected: [DateInterval]
        if let review = entry.row.receiveReview {
            guard case let .overlap(_, _, meetings) = review.reason else { throw Policy.changed }
            expected = meetings
        } else { expected = [] }
        guard try meetings(in: slot, query: query) == expected else { throw Policy.changed }
    }
}
