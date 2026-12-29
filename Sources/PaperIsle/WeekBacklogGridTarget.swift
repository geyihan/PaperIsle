import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

/// Keep hover state in a single column. Moving the cursor within the same
/// snapped slot should not rebuild the week, the search results or the rail.
struct WeekGridDropTarget: ViewModifier {
    private enum Style {
        static let inset: CGFloat = 2
        static let minimumLabelHeight: CGFloat = 18
        static let warningHeight: CGFloat = 34
        static let scale: CGFloat = 0.75
        static let invalid = "不可排期"
    }

    let day: Date
    let snapshot: DayTimelineSnapshot?
    let calendarVisible: Bool
    let source: PlanItem?
    let partID: UUID?
    let remainder: PlanRemainder?
    let bounds: GanttDateBounds?
    let catalog: OmniCatalog?
    let settings: PlanCapacitySettings
    let session: UUID
    let hourHeight: CGFloat
    @Binding var delivery: WeekGridDrop.Delivery
    @UIState private var minute: Int?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                if let source, let minute {
                    marker(source, minute: minute)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onDrop(of: Delegate.types, delegate: Delegate(day: day, session: session,
                hourHeight: hourHeight, hover: $minute, delivery: $delivery))
            .onChange(of: source?.id) { _, id in if id == nil { minute = nil } }
            .onChange(of: session) { _, _ in minute = nil }
    }

    private func marker(_ item: PlanItem, minute: Int) -> some View {
        let slot = bounds.flatMap {
            try? WeekGridDrop(item: item, day: day, minute: minute, catalog: catalog, settings: settings,
                              bounds: $0, partID: partID, remainder: remainder)
        }
        let warning = slot?.warning(for: item, snapshot: snapshot, calendarVisible: calendarVisible, settings: settings)
        let color = slot == nil ? Color.red : (warning == nil ? Ink.accent : PlanCalendarLayout.amber)
        let available = DayTimelineLayout.y(forMinute: PlanClock.minutesPerDay - minute, hourHeight: hourHeight)
        let duration = slot?.minutes ?? DayTimelineLayout.minBlockMinutes
        let height = min(available, DayTimelineLayout.y(forMinute: duration, hourHeight: hourHeight))
        let overlap = snapshot?.overlapMinutes(excluding: .init(taskID: item.id, partID: partID),
            start: minute, minutes: duration, calendarVisible: calendarVisible, settings: settings) ?? .zero
        let labelHeight = warning == nil ? Style.minimumLabelHeight : Style.warningHeight
        let y = DayTimelineLayout.y(forMinute: minute, hourHeight: hourHeight)
        return RoundedRectangle(cornerRadius: ControlLayout.radius)
            .fill(color.opacity(GanttDragUI.tint))
            .overlay {
                RoundedRectangle(cornerRadius: ControlLayout.radius)
                    .strokeBorder(color, lineWidth: Style.inset)
            }
            .frame(height: height)
            .overlay(alignment: .top) {
                VStack(spacing: .zero) {
                    if let slot {
                        Text(slot.clock.label + PlanCalendarLayout.separator + PlanTimeModel.formatMinutes(slot.minutes))
                        if let warning {
                            Text(overlap > .zero && warning != .deadline ? GridPartLabel.warning(overlap) : warning.rawValue)
                        }
                    } else {
                        Text(Style.invalid)
                    }
                }
                .font(.caption2.bold().monospacedDigit())
                .lineLimit(PlanCalendarLayout.secondaryLines)
                .minimumScaleFactor(Style.scale)
                .foregroundStyle(Ink.primary)
                .padding(.horizontal, Style.inset)
                .frame(maxWidth: .infinity)
                .frame(height: labelHeight)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                .overlay { RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(color) }
                .offset(y: y >= labelHeight ? -labelHeight : .zero)
            }
            .padding(.horizontal, Style.inset)
            .offset(y: y)
    }

    private struct Delegate: DropDelegate {
        static let types: [UTType] = [.paperIslePlanSchedule]
        static let singleTask = 1
        let day: Date
        let session: UUID
        let hourHeight: CGFloat
        @Binding var hover: Int?
        @Binding var delivery: WeekGridDrop.Delivery

        func dropEntered(info: DropInfo) { update(info) }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            update(info)
            return DropProposal(operation: .move)
        }

        private func update(_ info: DropInfo) {
            let next = WeekGridDrop.minute(y: info.location.y, hourHeight: hourHeight)
            if hover != next { hover = next }
        }

        func dropExited(info: DropInfo) { hover = nil }

        func performDrop(info: DropInfo) -> Bool {
            hover = nil
            let providers = info.itemProviders(for: Self.types)
            guard providers.count == Self.singleTask, let provider = providers.first,
                  let minute = WeekGridDrop.minute(y: info.location.y, hourHeight: hourHeight) else { return false }
            let zone = TimeZone.current
            let token = delivery.begin()
            // The provider can resolve after a refresh. Publish only a receipt here.
            // The grid resolves it using current inputs before forwarding the proposal.
            _ = provider.loadTransferable(type: PlanDragPayload.self) { result in
                Task { @MainActor in
                    let receipt = WeekGridDrop.Receipt(gridSession: session, payload: try? result.get(),
                                                       day: day, minute: minute, zone: zone)
                    delivery.finish(receipt, token: token)
                }
            }
            return true
        }
    }
}
