import SwiftUI

/// Only the calendar snapshot supplies this action. Other screens share task
/// rows, including read-only reviews, but never inherit a write destination.
struct PlanCalendarSyncAction: Sendable {
    let origins: Set<PlanOrigin>
    let catalog: OmniCatalog?
    let eligibility: CalendarTaskProjection.Eligibility
    let linkedOccurrences: Set<UUID>
    let open: @MainActor @Sendable (PlanItem) -> Void

    func allows(_ item: PlanItem) -> Bool {
        guard origins.contains(item.origin), eligibility.allows(item) else { return false }
        // A prior event still needs review when the clock was cleared or the
        // task completed. A new occurrence cannot inherit its predecessor's link.
        if linkedOccurrences.contains(item.reviewIdentity) { return true }
        guard item.isUnfinished, let day = item.planned else { return false }
        return DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog) != nil
    }
}

private struct PlanCalendarSyncKey: EnvironmentKey {
    static let defaultValue: PlanCalendarSyncAction? = nil
}

extension EnvironmentValues {
    var planCalendarSync: PlanCalendarSyncAction? {
        get { self[PlanCalendarSyncKey.self] }
        set { self[PlanCalendarSyncKey.self] = newValue }
    }
}

struct PlanCalendarSyncButton: View {
    @Environment(\.planCalendarSync) private var action
    let item: PlanItem

    var body: some View {
        if let action, action.allows(item) {
            Button { action.open(item) } label: {
                Label(CalendarSyncPolicy.export, systemImage: CalendarSyncPolicy.icon)
            }
        }
    }
}
