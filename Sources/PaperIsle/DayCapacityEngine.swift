import Foundation
import CoreGraphics

struct DayCapacitySummary: Equatable, Sendable, Identifiable {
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
                return (scheduledMinutes > .zero || scheduledCount > .zero) ? 1.5 : .zero
            }
            return Double(scheduledMinutes) / Double(availableMinutes)
        case .count:
            guard dailyCountLimit > .zero else { return .zero }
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
                parts.append("已估时 \(PlanTimeModel.formatHours(scheduledMinutes)) + \(unestimatedCount) 项未估时")
            } else {
                parts.append("已排 \(PlanTimeModel.formatHours(scheduledMinutes))")
            }
            if meetingMinutes > .zero {
                parts.append("日容量 \(PlanTimeModel.formatHours(dailyWorkMinutes)) - 会议 \(PlanTimeModel.formatHours(meetingMinutes)) = 可用 \(PlanTimeModel.formatHours(availableMinutes))")
            } else {
                parts.append("净可用 \(PlanTimeModel.formatHours(availableMinutes))")
            }
            parts.append("共 \(scheduledCount) 项未完任务")
        case .count:
            parts.append("已排 \(scheduledCount) / 上限 \(dailyCountLimit) 项")
            if scheduledMinutes > .zero {
                parts.append("已估时 \(PlanTimeModel.formatHours(scheduledMinutes))")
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
        let normalizedDays = days.map { calendar.startOfDay(for: $0) }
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
        for item in universe where !item.missing && (item.status == .todo || item.status == .doing) && item.planned != nil {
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

        for item in items {
            guard !item.missing,
                  item.status == .todo || item.status == .doing,
                  let planned = item.planned else { continue }
            if item.origin == .local, scheduledParentLocal.contains(item.id) { continue }
            if item.origin == .omniFocus, let remoteID = item.remoteID,
               scheduledParentRemote.contains(remoteID) { continue }
            let day = calendar.startOfDay(for: planned)
            guard daySet.contains(day) else { continue }
            if !settings.includeUnavailableInWorkload {
                let availability = PlanTimeModel.availability(
                    for: item,
                    referenceDay: day,
                    catalog: catalog,
                    projectStatuses: projectStatuses,
                    blockedByDependency: blockedByDependency,
                    calendar: calendar
                )
                guard availability.isAvailable else { continue }
            }
            scheduledCounts[day, default: .zero] += 1
            if let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) {
                scheduledMinutes[day, default: .zero] += minutes
            } else {
                unestimatedCounts[day, default: .zero] += 1
            }
        }

        var result = [Date: DayCapacitySummary]()
        result.reserveCapacity(daySet.count)
        for day in daySet {
            let meeting = CalendarBusyEngine.meetingMinutes(on: day, spans: busy, calendar: calendar)
            let available = max(.zero, settings.dailyWorkMinutes - meeting)
            result[day] = DayCapacitySummary(
                date: day,
                mode: settings.mode,
                dailyWorkMinutes: settings.dailyWorkMinutes,
                meetingMinutes: meeting,
                availableMinutes: available,
                scheduledMinutes: scheduledMinutes[day, default: .zero],
                unestimatedCount: unestimatedCounts[day, default: .zero],
                scheduledCount: scheduledCounts[day, default: .zero],
                dailyCountLimit: settings.dailyCountLimit
            )
        }
        return result
    }
}
