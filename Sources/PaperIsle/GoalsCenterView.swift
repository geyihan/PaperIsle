import SwiftUI
import IslePlanning

/// Persists in-memory navigation state for goal cycle and week-grid navigation.
@MainActor
final class GoalsNavigationState: ObservableObject {
    @Published var selectedCycleID: UUID?
    @Published var activeTab: GoalsUI.SubTab = .overview
    @Published var selectedWeekIndex: Int?
    @Published var selectedGoalID: UUID?
    @Published var filterDomain: String?
    @Published var topGoalID: UUID?

    func select(_ cycle: UUID?, week: Int? = nil, tab: GoalsUI.SubTab = .overview) {
        selectedCycleID = cycle
        selectedGoalID = nil
        topGoalID = nil
        filterDomain = nil
        selectedWeekIndex = week
        activeTab = tab
    }

    func openFromCalendar(cycleID: UUID, week: Int) {
        guard selectedCycleID == cycleID else {
            select(cycleID, week: week)
            return
        }
        selectedWeekIndex = week
        if activeTab == .history { activeTab = .overview }
    }

    /// A grid date denotes a civil Monday in the viewer's time zone. Leave
    /// evidence and commitment instants in the original cycle time zone.
    static func gridMonday(for date: Date, cycle: GoalCycle, zone: TimeZone = .current) throws -> Date {
        let cycleZone = try GoalCyclePolicy.validateTimeZone(cycle.timeZoneID)
        let key = try GoalCycleCalendar.mondayKey(containing: date, in: cycleZone)
        return try GoalCycleCalendar.decodeMonday(key, in: zone)
    }

    /// A nil selection follows the cycle clock. A manual choice remains fixed
    /// while navigating to a task or calendar and back.
    func displayWeek(in windows: [GoalWeekWindow], cycle: GoalCycle, now: Date) -> Int {
        let first = windows.first?.index ?? GoalCyclePolicy.executionWeeksRange.lowerBound
        if let selectedWeekIndex {
            return min(max(first, selectedWeekIndex), windows.last?.index ?? first)
        }
        if let end = cycle.endedEarlyAt { return windows.last(where: { $0.start < end })?.index ?? first }
        return windows.last(where: { $0.start <= now })?.index ?? first
    }

    @MainActor
    static func syncGridNavigation(for date: Date, cycle: GoalCycle, nav: GoalsNavigationState) -> Bool {
        guard let week = try? GoalCycleCalendar.windows(for: cycle).first(where: { !$0.isReviewWeek && $0.contains(date) }) else {
            return false
        }
        nav.selectedCycleID = cycle.id
        nav.selectedWeekIndex = week.index
        return true
    }
}
