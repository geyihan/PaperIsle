import Foundation
import CoreGraphics
import SwiftUI

/// Separates task duration from its deadline (`P-01`).
/// A split task spans the first through the last reservation for dependency
/// purposes. Only the reserved minutes count toward the individual days.
struct GanttScheduleSpan: Equatable, Sendable {
    let startDay: Date
    let durationDays: Int
    let estimatedEnd: Date
    let dueDay: Date?
    let conflict: Bool
    let isMilestone: Bool

    /// True when there is slack between `estimatedEnd` and `dueDay`.
    var hasBuffer: Bool {
        guard let dueDay, !conflict, !isMilestone else { return false }
        return PlanPolicy.calendar.compare(dueDay, to: estimatedEnd, toGranularity: .day) == .orderedDescending
    }

    /// True when the planned start is valid (`<= due`) yet duration extends past `dueDay`.
    var overrunsDue: Bool {
        guard let dueDay, !conflict, !isMilestone else { return false }
        return PlanPolicy.calendar.compare(estimatedEnd, to: dueDay, toGranularity: .day) == .orderedDescending
    }

    var overrunDays: Int {
        guard overrunsDue, let dueDay else { return .zero }
        return max(.zero, PlanPolicy.calendar.dateComponents([.day], from: dueDay, to: estimatedEnd).day ?? .zero)
    }

    static func durationDays(
        for item: PlanItem,
        catalog: OmniCatalog?,
        dailyWorkMinutes: Int = PlanCapacitySettings.defaultWorkMinutes,
        calendar: Calendar = PlanPolicy.calendar
    ) -> Int {
        if let parts = item.scheduleParts, let first = parts.first, let last = parts.last,
           first.day.timeIntervalSinceReferenceDate.isFinite, last.day.timeIntervalSinceReferenceDate.isFinite,
           let gap = calendar.dateComponents([.day], from: calendar.startOfDay(for: first.day),
                                              to: calendar.startOfDay(for: last.day)).day,
           gap >= .zero, gap < Int.max {
            return gap + PlanCapacitySettings.durationDaysRange.lowerBound
        }
        if let explicit = item.durationDays {
            return max(1, min(PlanCapacitySettings.durationDaysRange.upperBound, explicit))
        }
        if let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) {
            let work = max(1, dailyWorkMinutes)
            let days = Int(ceil(Double(minutes) / Double(work)))
            return max(1, min(PlanCapacitySettings.durationDaysRange.upperBound, days))
        }
        return 1
    }

    static func isMilestone(_ item: PlanItem, settings: PlanCapacitySettings) -> Bool {
        // Changing a tag preference must never hide existing reservations.
        guard item.scheduleParts == nil else { return false }
        if item.milestone == true { return true }
        if let tagID = settings.milestoneTagID {
            return item.tags.contains { $0.id == tagID }
        }
        return false
    }

    static func resolve(
        for item: PlanItem,
        planned: Date?,
        catalog: OmniCatalog?,
        settings: PlanCapacitySettings = .init(),
        calendar: Calendar = PlanPolicy.calendar
    ) -> GanttScheduleSpan? {
        let milestone = isMilestone(item, settings: settings)
        let dueDay = item.due.map { calendar.startOfDay(for: $0) }
        guard let planned else {
            if milestone, let dueDay {
                return GanttScheduleSpan(startDay: dueDay, durationDays: 1, estimatedEnd: dueDay,
                                         dueDay: dueDay, conflict: false, isMilestone: true)
            }
            return nil
        }
        let startDay = calendar.startOfDay(for: planned)
        let conflict = dueDay.map { calendar.compare($0, to: startDay, toGranularity: .day) == .orderedAscending } ?? false
        let days = milestone ? 1 : durationDays(for: item, catalog: catalog,
                                               dailyWorkMinutes: settings.dailyWorkMinutes, calendar: calendar)
        let end = calendar.date(byAdding: .day, value: max(0, days - 1), to: startDay) ?? startDay
        return GanttScheduleSpan(
            startDay: startDay,
            durationDays: days,
            estimatedEnd: end,
            dueDay: dueDay,
            conflict: conflict,
            isMilestone: milestone
        )
    }

    func covers(day: Date, calendar: Calendar = PlanPolicy.calendar) -> Bool {
        let target = calendar.startOfDay(for: day)
        return target >= startDay && target <= estimatedEnd
    }
}

/// Four-way hit regions on a Gantt task bar: body shift, left start resize,
/// right duration resize, and independent deadline diamond drag.
enum GanttDragKind: Equatable, Sendable {
    case shiftBody
    case resizeLeft
    case resizeRight
    case moveDue
}

struct GanttFourWayTarget: Equatable, Sendable {
    let kind: GanttDragKind
    let targetDay: Date
    let deltaDays: Int
    let newDurationDays: Int
    let conflict: Bool
}

struct GanttFourWayHitMap {
    let barRect: CGRect?
    let leftGrip: CGRect?
    let rightGrip: CGRect?
    let dueRect: CGRect?
    let span: GanttScheduleSpan

    private static let gripWidth: CGFloat = 10
    private static let dueHitRadius: CGFloat = 11

    init?(period: GanttPeriod, size: CGSize, span: GanttScheduleSpan, canMove: Bool, canMoveDue: Bool) {
        guard period.zoom != .month, !span.conflict,
              size.width.isFinite, size.height.isFinite, size.width > .zero, size.height > .zero else { return nil }
        self.span = span

        var resolvedBar: CGRect?
        var resolvedLeft: CGRect?
        var resolvedRight: CGRect?
        if canMove {
            if span.isMilestone {
                if let pos = period.position(of: span.startDay) {
                    let cx = pos * size.width
                    resolvedBar = CGRect(x: cx - Self.dueHitRadius, y: size.height * 0.5 - Self.dueHitRadius,
                                         width: Self.dueHitRadius * 2, height: Self.dueHitRadius * 2)
                }
            } else if let block = GanttBlock(period: period, size: size, planned: span.startDay, deadline: span.estimatedEnd) {
                resolvedBar = block.rect
                if !block.clippedStart && block.rect.width >= Self.gripWidth * 2.4 {
                    resolvedLeft = CGRect(x: block.rect.minX, y: block.rect.minY,
                                          width: Self.gripWidth, height: block.rect.height)
                }
                if !block.clippedEnd {
                    let rw = min(Self.gripWidth, max(6, block.rect.width * 0.35))
                    resolvedRight = CGRect(x: block.rect.maxX - rw, y: block.rect.minY,
                                           width: rw, height: block.rect.height)
                }
            }
        }

        var resolvedDue: CGRect?
        if canMoveDue, let due = span.dueDay, let pos = period.position(of: due) {
            let cx = pos * size.width
            let cy = size.height * 0.5
            let candidate = CGRect(x: cx - Self.dueHitRadius, y: cy - Self.dueHitRadius,
                                   width: Self.dueHitRadius * 2, height: Self.dueHitRadius * 2)
            // Keep due diamond hit distinct if it isn't completely buried inside the left grip.
            if resolvedLeft?.contains(CGPoint(x: cx, y: cy)) != true {
                resolvedDue = candidate
            }
        }

        guard resolvedBar != nil || resolvedDue != nil else { return nil }
        self.barRect = resolvedBar
        self.leftGrip = resolvedLeft
        self.rightGrip = resolvedRight
        self.dueRect = resolvedDue
    }

    func hit(at point: CGPoint) -> GanttDragKind? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        if let dueRect, dueRect.contains(point) {
            // If due diamond is separate from bar right edge, prioritize diamond;
            // if rightGrip overlaps it and bar is multi-day, let due win only past bar maxX.
            if let barRect, point.x <= barRect.maxX - 2 {
                // fall through to bar handles
            } else {
                return .moveDue
            }
        }
        if let leftGrip, leftGrip.contains(point) { return .resizeLeft }
        if let rightGrip, rightGrip.contains(point) { return .resizeRight }
        if let barRect, barRect.contains(point) { return .shiftBody }
        if let dueRect, dueRect.contains(point) { return .moveDue }
        return nil
    }

    static func computeTarget(
        kind: GanttDragKind,
        span: GanttScheduleSpan,
        draggedTo day: Date,
        calendar: Calendar = PlanPolicy.calendar
    ) -> GanttFourWayTarget {
        let target = calendar.startOfDay(for: day)
        switch kind {
        case .shiftBody:
            let delta = calendar.dateComponents([.day], from: span.startDay, to: target).day ?? .zero
            let newEnd = calendar.date(byAdding: .day, value: max(0, span.durationDays - 1), to: target) ?? target
            let conflict = span.dueDay.map { target > $0 || newEnd > $0 } ?? false
            return GanttFourWayTarget(kind: kind, targetDay: target, deltaDays: delta,
                                      newDurationDays: span.durationDays, conflict: conflict)
        case .resizeLeft:
            // Anchor estimatedEnd; minimum duration is 1 day.
            let clampedStart = min(target, span.estimatedEnd)
            let delta = calendar.dateComponents([.day], from: span.startDay, to: clampedStart).day ?? .zero
            let newDur = max(1, (calendar.dateComponents([.day], from: clampedStart, to: span.estimatedEnd).day ?? 0) + 1)
            let conflict = span.dueDay.map { clampedStart > $0 } ?? false
            return GanttFourWayTarget(kind: kind, targetDay: clampedStart, deltaDays: delta,
                                      newDurationDays: min(PlanCapacitySettings.durationDaysRange.upperBound, newDur),
                                      conflict: conflict)
        case .resizeRight:
            // Anchor startDay; adjust durationDays (min 1).
            let clampedEnd = max(target, span.startDay)
            let newDur = max(1, (calendar.dateComponents([.day], from: span.startDay, to: clampedEnd).day ?? 0) + 1)
            let capped = min(PlanCapacitySettings.durationDaysRange.upperBound, newDur)
            let delta = capped - span.durationDays
            let conflict = span.dueDay.map { clampedEnd > $0 } ?? false
            return GanttFourWayTarget(kind: kind, targetDay: clampedEnd, deltaDays: delta,
                                      newDurationDays: capped, conflict: conflict)
        case .moveDue:
            let base = span.dueDay ?? span.estimatedEnd
            let delta = calendar.dateComponents([.day], from: base, to: target).day ?? .zero
            let conflict = target < span.startDay
            return GanttFourWayTarget(kind: kind, targetDay: target, deltaDays: delta,
                                      newDurationDays: span.durationDays, conflict: conflict)
        }
    }
}
