import SwiftUI
import IsleCore

private enum BoardFaceUI {
    static let complete = "标记完成", reopen = "重新打开", schedule = "安排时间"
    static let empty = "circle", started = "circle.lefthalf.filled", checked = "checkmark.circle.fill"
    static let selected = "checkmark.circle.fill", unselected = "circle"
    static let calendar = "calendar", pin = "pin.fill"
    static let selectedStroke: CGFloat = 2
    static let badgePriority: Double = 1
}

extension TaskBoardScope.Card {
    var readOnlyHint: String? {
        if isHistorical { return OmniCompletionAccess.history.message }
        return closedProject ? TaskBoardUI.closedHint : nil
    }
}

/// Independent button targets keep the title, completion and scheduling actions
/// accessible without intercepting the surrounding card's drag or drop.
struct TaskBoardCardFace<Priority: View, Actions: View, Progress: View>: View {
    private typealias UI = BoardFaceUI
    let row: TaskBoardScope.Card
    let detail: TaskBoardCardDetail?
    let inset: CGFloat
    let pinned: Bool
    let highlighted: Bool
    let selected: Bool
    let select: (() -> Void)?
    let edit: (() -> Void)?
    let toggle: (() -> Void)?
    let reschedule: (() -> Void)?
    let restore: (() -> Void)?
    @ViewBuilder let priority: () -> Priority
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let progress: () -> Progress
    @UIState private var peekPresented = false
    @UIState private var cardHovering = false
    @UIState private var peekHovering = false
    @UIState private var peekToken = UUID()
    @Environment(\.boardGoalBadges) private var goalBadges

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MistLayout.gap)
        let project = row.projectLabel
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(alignment: .top, spacing: MistLayout.gap) {
                selection
                completion
                title
                actions()
            }
            HStack(spacing: MistLayout.gap) {
                Text(verbatim: project).font(.caption).foregroundStyle(Ink.secondary)
                    .lineLimit(TaskBoardUI.single).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading).help(project)
                priority().layoutPriority(UI.badgePriority)
            }
            if let badge = goalBadges[row.item.reviewIdentity] {
                Text(verbatim: badge).font(.caption).foregroundStyle(Ink.accent)
                    .lineLimit(TaskBoardUI.single).help(badge)
            }
            schedule
            progress()
            if let actual = detail?.actual {
                Text(verbatim: actual).font(.caption).monospacedDigit().foregroundStyle(Ink.secondary)
            }
            footer
        }
        .disabled(row.readOnlyHint != nil)
        .padding(inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.sheet, in: shape)
        .overlay(shape.strokeBorder(highlighted ? Ink.accent : Ink.edge,
                                    lineWidth: highlighted ? UI.selectedStroke : MistLayout.separator)
            .allowsHitTesting(false))
        .onHover { hovering in updatePeekHover(hovering, card: true) }
        .popover(isPresented: $peekPresented, attachmentAnchor: .point(.leading), arrowEdge: .leading) {
            TaskBoardCardPeek(row: row, detail: detail, hover: { hovering in
                updatePeekHover(hovering, card: false)
            }, close: closePeek)
        }
        .simultaneousGesture(TapGesture().onEnded { closePeek() })
        .onExitCommand { closePeek() }
        .onDisappear { closePeek() }
    }

    private func updatePeekHover(_ hovering: Bool, card: Bool) {
        if card { cardHovering = hovering } else { peekHovering = hovering }
        let token = UUID()
        peekToken = token
        let delay: Duration = hovering ? TaskBoardCardPeekUI.openDelay : TaskBoardCardPeekUI.closeDelay
        Task { @MainActor in
            do { try await Task.sleep(for: delay) } catch { return }
            guard peekToken == token else { return }
            if cardHovering || peekHovering {
                peekPresented = true
            } else {
                peekPresented = false
            }
        }
    }

    private func closePeek() {
        peekToken = UUID()
        cardHovering = false
        peekHovering = false
        peekPresented = false
    }

    private var mark: some View {
        let active = row.execution == .doing
        return Image(systemName: row.finished ? UI.checked : (active ? UI.started : UI.empty))
            .foregroundStyle(row.finished ? Ink.completion : (active ? Ink.accent : Ink.secondary))
            .font(.body.weight(.medium)).contentShape(Rectangle())
    }

    @ViewBuilder private var completion: some View {
        if let toggle, row.readOnlyHint == nil {
            let action = row.finished ? UI.reopen : UI.complete
            Button(action: toggle) { mark }.buttonStyle(.plain).help(action)
                .accessibilityLabel(action).accessibilityValue(Text(verbatim: row.item.title))
        } else {
            mark.accessibilityHidden(true)
        }
    }

    @ViewBuilder private var selection: some View {
        if let select {
            Button(action: select) {
                Image(systemName: selected ? UI.selected : UI.unselected)
                    .foregroundStyle(selected ? Ink.accent : Ink.secondary)
                    .font(.body.weight(.medium))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(selected ? "取消选择" : "选择任务")
            .accessibilityLabel(selected ? "取消选择" : "选择任务")
        }
    }

    @ViewBuilder private var title: some View {
        let text = Text(verbatim: row.item.title).font(.body.weight(.medium))
            .strikethrough(row.finished)
            .foregroundStyle(row.finished ? Ink.secondary : Ink.primary)
            .lineLimit(TaskBoardUI.titleLines).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        if let edit, row.readOnlyHint == nil {
            Button(action: edit) { text }.buttonStyle(.plain)
                .help([row.parent, row.item.title].compactMap { $0 }.joined(separator: PlanCalendarLayout.separator))
        } else {
            text.help(row.readOnlyHint ?? row.item.title)
        }
    }

    @ViewBuilder private var schedule: some View {
        if !row.finished {
            if let reschedule, row.readOnlyHint == nil {
                let label = detail?.schedule ?? UI.schedule
                Button(action: reschedule) {
                    HStack(alignment: .firstTextBaseline, spacing: MistLayout.gap) {
                        Image(systemName: UI.calendar)
                        Text(verbatim: label).monospacedDigit().multilineTextAlignment(.leading)
                    }.font(.caption).foregroundStyle(Ink.accent)
                }.buttonStyle(.plain).help(detail?.slots ?? label)
            } else if let label = detail?.schedule {
                Text(verbatim: label).font(.caption).monospacedDigit().help(detail?.slots ?? label)
            }
        }
    }

    private var footer: some View {
        let status = row.isHistorical ? OmniCompletionAccess.Marker.past.rawValue :
            (row.finished ? TaskBoardPolicy.finished : row.action?.boardLabel ?? PlanPolicy.unknown)
        return VStack(alignment: .leading, spacing: MistLayout.compact) {
            HStack(spacing: MistLayout.gap) {
                Text(verbatim: status).foregroundStyle(row.finished ? Ink.completion : Ink.accent)
                if !row.finished, row.phase != .unscheduled {
                    Text(row.phase.label).foregroundStyle(row.phase.color)
                }
                Spacer(minLength: .zero)
                if pinned, let restore, row.readOnlyHint == nil {
                    Button(action: restore) {
                        Label(PlannerCardUI.manual, systemImage: UI.pin)
                    }.buttonStyle(.plain).foregroundStyle(Ink.secondary)
                        .help(PlannerCardUI.restore).accessibilityLabel(PlannerCardUI.restore)
                }
            }
            if let date = detail?.date { Text(verbatim: date).foregroundStyle(Ink.secondary) }
        }.font(.caption)
    }
}
