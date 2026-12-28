import SwiftUI

/// Keyboard navigation follows the actual grid columns and the expanded state
/// of the untimed band. Backlog suggestions and meeting blocks aren't tasks here.
enum TimelineVisibleTasks: PreferenceKey {
    static let defaultValue = Set<UUID>()
    static func reduce(value: inout Set<UUID>, nextValue: () -> Set<UUID>) {
        value.formUnion(nextValue())
    }

    static func ids(_ data: DayTimelineSnapshot?, limit: Int?) -> Set<UUID> {
        guard let data else { return [] }
        var ids = Set(data.timedBlocks.map(\.item.id))
        let count = max(.zero, limit ?? data.untimedItems.count)
        ids.formUnion(data.untimedItems.prefix(count).map(\.id))
        return ids
    }
}

extension View {
    func timelineFocus(_ item: PlanItem, selected: UUID?) -> some View {
        overlay {
            if item.id == selected {
                RoundedRectangle(cornerRadius: PlanCalendarLayout.secondaryInset)
                    .strokeBorder(Ink.accent, lineWidth: MistLayout.verticalInset)
                    .allowsHitTesting(false)
            }
        }.accessibilityAddTraits(item.id == selected ? .isSelected : [])
    }
}
