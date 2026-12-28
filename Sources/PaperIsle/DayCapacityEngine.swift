import Foundation
import CoreGraphics
import OSLog

struct DayCapacitySummary: Equatable, Sendable, Identifiable {
    private static let overloadRatio = 1.5

    var id: Date { date }
    let date: Date
    let mode: PlanCapacitySettings.Mode
    let dailyWorkMinutes: Int
    let meetingMinutes: Int
    let availableMinutes: Int
    let scheduledMinutes: Int
    let unestimatedCount: Int
    let scheduledCount: Int
    let dailyCountLimit: Int

    var isOverloaded: Bool {
        switch mode {
        case .hours:
            return scheduledMinutes > availableMinutes || (availableMinutes == .zero && scheduledCount > .zero)
        case .count:
            return scheduledCount > dailyCountLimit
        }
    }

    var loadRatio: Double {
        switch mode {
        case .hours:
            guard availableMinutes > .zero else {
                return isOverloaded ? Self.overloadRatio : .zero
            }
            return Double(scheduledMinutes) / Double(availableMinutes)
        case .count:
            guard dailyCountLimit > .zero else { return isOverloaded ? Self.overloadRatio : .zero }
            return Double(scheduledCount) / Double(dailyCountLimit)
        }
    }

    var loadFraction: CGFloat {
        CGFloat(min(1.0, max(.zero, loadRatio)))
    }

    var compactLabel: String {
        switch mode {
        case .hours:
            let used = PlanTimeModel.formatHours(scheduledMinutes)
            let avail = PlanTimeModel.formatHours(availableMinutes)
            if unestimatedCount > .zero {
                return "\(used)+\(unestimatedCount)/\(avail)"
            }
            return "\(used)/\(avail)"
        case .count:
            return "\(scheduledCount)/\(dailyCountLimit)"
        }
    }

    var tooltip: String {
        var parts = [String]()
        switch mode {
        case .hours:
            if unestimatedCount > .zero {
                parts.append("已排 \(PlanTimeModel.formatHours(scheduledMinutes)) + \(unestimatedCount) 项未估时")
            } else {
                parts.append("已排 \(PlanTimeModel.formatHours(scheduledMinutes))")
            }
            if meetingMinutes > .zero {
                parts.append("日容量 \(PlanTimeModel.formatHours(dailyWorkMinutes))，会议 \(PlanTimeModel.formatHours(meetingMinutes))，净可用 \(PlanTimeModel.formatHours(availableMinutes))")
            } else {
                parts.append("净可用 \(PlanTimeModel.formatHours(availableMinutes))")
            }
            parts.append("共 \(scheduledCount) 项未完任务")
        case .count:
            parts.append("已排 \(scheduledCount) / 上限 \(dailyCountLimit) 项")
            if scheduledMinutes > .zero {
                parts.append("已排时长 \(PlanTimeModel.formatHours(scheduledMinutes))")
            }
            if unestimatedCount > .zero {
                parts.append("\(unestimatedCount) 项未估时")
            }
        }
        if isOverloaded { parts.append("负荷超限") }
        return parts.joined(separator: " · ")
    }
}

/// Shared daily capacity engine used across day view, week view, Gantt chart,
/// and workload analysis to keep load accounting strictly consistent.
enum DayCapacityEngine {
    /// The first part is mirrored into planned/plannedClock for older readers.
    /// Each date reserves its own minutes regardless of the task's total estimate.
    static func partMinutes(_ parts: [PlanSchedulePart], days: Set<Date>, calendar: Calendar) -> [Date: Int] {
        guard parts.count <= PlanSchedulePart.maximumCount else { return [:] }
        var seen = Set<UUID>()
        var minutes = [Date: Int]()
        for part in parts {
            guard (try? PlanPolicy.validateDate(part.day)) != nil else { continue }
            let day = calendar.startOfDay(for: part.day)
            guard days.contains(day), seen.insert(part.id).inserted,
                  (try? part.interval(calendar: calendar)) != nil else { continue }
            minutes[day, default: .zero] += part.minutes
        }
        return minutes
    }

    static func summarize(
        days: [Date],
        items: [PlanItem],
        allItems: [PlanItem]? = nil,
        catalog: OmniCatalog?,
        dependencies: [PlanDependency] = [],
        timeIndex: PlanTimeIndex? = nil,
        settings: PlanCapacitySettings = .init(),
        busy: [CalendarBusySpan] = [],
        calendar: Calendar = PlanPolicy.calendar
    ) -> [Date: DayCapacitySummary] {
        let normalizedDays = days.compactMap { day -> Date? in
            guard (try? PlanPolicy.validateDate(day)) != nil else { return nil }
            return calendar.startOfDay(for: day)
        }
        let daySet = Set(normalizedDays)
        guard !daySet.isEmpty else { return [:] }

        let universe = allItems ?? items
        let timeData = timeIndex ?? PlanTimeIndex(items: universe, catalog: catalog, dependencies: dependencies)
        let projectStatuses = timeData.statuses
        let blockedByDependency = timeData.blocked

        // Identify parents that have open independently-scheduled children so
        // container + child are not double-counted in the same capacity rollup.
        var scheduledParentLocal = Set<UUID>()
        var scheduledParentRemote = Set<String>()
        for item in universe where item.isUnfinished && (item.planned != nil || item.scheduleParts != nil) {
            if let parentLocal = item.localParentID {
                scheduledParentLocal.insert(parentLocal)
            }
            if item.origin == .omniFocus, let remoteID = item.remoteID, let parentRemote = catalog?.parents[remoteID] {
                scheduledParentRemote.insert(parentRemote)
            }
        }

        var scheduledMinutes = [Date: Int]()
        var unestimatedCounts = [Date: Int]()
        var scheduledCounts = [Date: Int]()

        func reserve(_ item: PlanItem, on day: Date, minutes: Int?) {
            if !settings.includeUnavailableInWorkload {
                let availability = PlanTimeModel.availability(
                    for: item,
                    referenceDay: day,
                    catalog: catalog,
                    projectStatuses: projectStatuses,
                    blockedByDependency: blockedByDependency,
                    calendar: calendar
                )
                guard availability.isAvailable else { return }
            }
            scheduledCounts[day, default: .zero] += 1
            if let minutes, PlanCapacitySettings.estimatedRange.contains(minutes) {
                scheduledMinutes[day, default: .zero] += minutes
            } else {
                unestimatedCounts[day, default: .zero] += 1
            }
        }

        var seen = Set<UUID>()
        var reservedDays = Int.zero
        for item in items where item.isUnfinished && seen.insert(item.id).inserted {
            if item.origin == .local, scheduledParentLocal.contains(item.id) { continue }
            if item.origin == .omniFocus, let remoteID = item.remoteID,
               scheduledParentRemote.contains(remoteID) { continue }
            if let parts = item.scheduleParts {
                for (day, minutes) in partMinutes(parts, days: daySet, calendar: calendar) {
                    reservedDays += 1
                    reserve(item, on: day, minutes: minutes)
                }
            } else if let planned = item.planned, (try? PlanPolicy.validateDate(planned)) != nil {
                let day = calendar.startOfDay(for: planned)
                guard daySet.contains(day) else { continue }
                reserve(item, on: day, minutes: PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog))
            }
        }
        if reservedDays > .zero || settings.availabilityWindows != nil {
            PlanArchivePolicy.log.debug("Capacity days=\(daySet.count), split task days=\(reservedDays), windowed=\(settings.availabilityWindows != nil)")
        }

        var result = [Date: DayCapacitySummary]()
        result.reserveCapacity(daySet.count)
        for day in daySet {
            let budget = DayCapacityBudget(day: day, settings: settings, busy: busy, calendar: calendar)
            result[day] = DayCapacitySummary(
                date: day,
                mode: settings.mode,
                dailyWorkMinutes: budget.dailyWorkMinutes,
                meetingMinutes: budget.meetingMinutes,
                availableMinutes: budget.availableMinutes,
                scheduledMinutes: scheduledMinutes[day, default: .zero],
                unestimatedCount: unestimatedCounts[day, default: .zero],
                scheduledCount: scheduledCounts[day, default: .zero],
                dailyCountLimit: budget.dailyCountLimit
            )
        }
        return result
    }
}
