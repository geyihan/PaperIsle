import SwiftUI

extension PlanExecution.Phase {
    var color: Color {
        switch self {
        case .current, .doing: Ink.accent
        case .missed: PlanCalendarLayout.amber
        case .done: Ink.completion
        case .upcoming, .unscheduled, .cancelled: Ink.secondary
        }
    }
}

/// Keep day differences in the same local calendar as the summary, including
/// across daylight-saving transitions. A due time is distinct from a work day.
struct PlanCalendarMark {
    private typealias Layout = PlanCalendarLayout
    let item: PlanItem
    let today: Date
    var completion: OmniCompletionAccess = .disabled
    var running = false
    var phase: PlanExecution.Phase?
    var displayedStatus: PlanStatus { item.displayedStatus(running: running) }

    private var calendar: Calendar { PlanPolicy.calendar }

    var marker: OmniCompletionAccess.Marker? { completion.marker(item) }
    var isPending: Bool { item.origin == .omniFocus && completion.pending == item.id }
    var canToggle: Bool {
        if item.origin == .omniFocus { return completion.allows(item) }
        return item.status != .cancelled && !item.missing && !item.closedLocalOccurrence
    }
    /// The keyboard and row button must agree even for cancelled rows included in a review.
    var toggleTarget: PlanStatus? {
        guard canToggle else { return nil }
        return item.status == .done ? .todo : .done
    }
    var canReveal: Bool { !item.documentKeys.isEmpty || (item.remoteID != nil && !item.missing) }
    var glyph: String {
        if item.missing { return "questionmark.circle" }
        switch displayedStatus {
        case .todo: return "circle"
        case .doing: return "circle.lefthalf.filled"
        case .done: return "checkmark.circle.fill"
        case .cancelled: return "minus.circle"
        }
    }

    var symbolTone: Color {
        guard !item.missing else { return Layout.amber }
        switch displayedStatus {
        case .todo, .cancelled: return Ink.secondary
        case .doing: return Layout.running
        case .done: return Ink.completion
        }
    }

    var stateLabel: String {
        if item.missing { return "来源未找到" }
        if item.localRepeat?.skipped == true { return LocalRepeatPolicy.skippedLabel }
        if displayedStatus == .todo, let phase { return phase.label }
        return displayedStatus.label
    }
    var toggleLabel: String {
        if item.origin == .omniFocus { return completion.hint(item) }
        if !canToggle { return Layout.details }
        return item.status == .done ? "重新打开任务" : "标为已完成"
    }
    var statusHelp: String {
        let status = [marker?.rawValue, stateLabel, toggleLabel].compactMap { $0 }.joined(separator: Layout.separator)
        guard item.origin == .omniFocus, !canToggle, !isPending else { return status }
        return status + Layout.separator + Layout.details
    }
    var sourceLabel: String {
        if !item.documentKeys.isEmpty { return "打开关联文档" }
        return "在 OmniFocus 中打开"
    }

    func category(_ group: PlanGroup, projectLabels: PlanProjectLabels = .init()) -> String? {
        switch group {
        case .tag:
            guard let first = item.tags.first else { return nil }
            return item.tags.count > 1 ? "\(first.name) +\(item.tags.count - 1)" : first.name
        case .project: return item.project.map { projectLabels.label(for: $0) }
        case .library: return item.libraryName
        }
    }

    func path(_ group: PlanGroup, projectLabels: PlanProjectLabels = .init()) -> String {
        switch group {
        case .tag: return item.tags.map(\.fullName).joined(separator: "、")
        case .project: return item.project.map { projectLabels.fullLabel(for: $0) } ?? group.unassigned
        case .library: return item.libraryName ?? group.unassigned
        }
    }

    func movement(review: Bool) -> String? {
        guard let original = item.original else { return nil }
        if let current = item.planned {
            guard !calendar.isDate(original, inSameDayAs: current) else { return nil }
            if review { return "改至 " + current.formatted(Desktop.dateFormat) }
        } else if review { return "移回未排期" }
        return "原定 " + original.formatted(Desktop.dateFormat)
    }

    var lateDays: Int? {
        guard !item.missing, item.status == .done, let completion = item.completed,
              let original = item.completionTarget else { return nil }
        return max(.zero, calendar.dateComponents([.day], from: calendar.startOfDay(for: original),
                                                  to: calendar.startOfDay(for: completion)).day ?? .zero)
    }

    /// A current assignment can slip even when the deadline is still ahead.
    /// Keep completion lateness and the precise deadline warning independent.
    func plannedOverdueDays(isContext: Bool) -> Int? {
        guard !isContext, item.isUnfinished, let planned = item.lastScheduledDay,
              planned.timeIntervalSinceReferenceDate.isFinite, today.timeIntervalSinceReferenceDate.isFinite,
              let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: planned),
                                                to: calendar.startOfDay(for: today)).day,
              days > .zero else { return nil }
        return days
    }

    var warning: String? {
        if item.missing { return stateLabel }
        switch item.status {
        case .done:
            guard let completed = item.completed else { return "完成时间未知" }
            if let lateDays, lateDays > .zero { return "晚 \(lateDays) 天" }
            if PlanDeadline.hasPassed(item, at: completed) { return "逾期完成" }
        case .todo, .doing:
            if PlanDeadline.hasPassed(item, at: today) { return "已逾期" }
        case .cancelled: return nil
        }
        return nil
    }
}

/// A day column labels only that day's reservations. The full task remains
/// the target of editing and completion.
struct PlanCalendarReservations: Equatable {
    private static let single = 1
    let label: String
    let detail: String
    let minutes: Int

    init?(_ item: PlanItem, on day: Date, calendar: Calendar = PlanPolicy.calendar) {
        guard let parts = item.scheduleParts, parts.count <= PlanSchedulePart.maximumCount,
              day.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let slots = parts.filter { calendar.isDate($0.day, inSameDayAs: day) }
        guard let first = slots.first, slots.allSatisfy({ PlanSchedulePart.minutesRange.contains($0.minutes) })
        else { return nil }
        label = slots.count == Self.single ? first.clock.label : "\(slots.count) 段"
        detail = slots.map { "\($0.clock.label)–\($0.endLabel)" }.joined(separator: PlanCalendarLayout.separator)
        minutes = slots.reduce(.zero) { $0 + $1.minutes }
    }
}

private enum WeekRowStyle {
    static let statusSize: CGFloat = 16
    static let ring: CGFloat = 1.5
    static let coreInset: CGFloat = 3
    static let dot = WeekPlanStyle.dot
    static let start = "标为进行中"
    static let reset = "改回未开始"
    static let deadline = "已过截止时间"
    static let labelGap: CGFloat = 7
    static let lineGap: CGFloat = 3
    static func overdue(_ days: Int) -> String { "超期 \(days) 天" }
}

/// Keep each marker with its label. A long project name can still wrap or
/// truncate within the space left by a nested task's indentation.
private struct WeekTaskLabelFlow: Layout {
    private typealias Style = WeekRowStyle

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(subviews, width: bounds.width, origin: bounds.origin)
    }

    private func arrange(_ children: Subviews, width: CGFloat?, origin: CGPoint? = nil) -> CGSize {
        let limit = max(.zero, width ?? .greatestFiniteMagnitude)
        var x = CGFloat.zero, y = CGFloat.zero, height = CGFloat.zero, widest = CGFloat.zero
        var row = [(child: LayoutSubview, x: CGFloat, size: CGSize)]()
        func placeRow() {
            guard let origin else { return }
            for item in row {
                item.child.place(at: CGPoint(x: origin.x + item.x, y: origin.y + y + height / 2),
                                 anchor: .leading, proposal: ProposedViewSize(item.size))
            }
        }
        for child in children {
            var size = child.sizeThatFits(.unspecified)
            guard size.width > .zero && size.height > .zero else { continue }
            if size.width > limit {
                size = child.sizeThatFits(ProposedViewSize(width: limit, height: nil))
                size.width = min(size.width, limit)
            }
            if x > .zero && x + size.width > limit {
                placeRow()
                row.removeAll(keepingCapacity: true)
                y += height + Style.lineGap
                x = .zero
                height = .zero
            }
            if origin != nil { row.append((child, x, size)) }
            height = max(height, size.height)
            widest = max(widest, x + size.width)
            x += size.width + Style.labelGap
        }
        placeRow()
        return CGSize(width: widest, height: y + height)
    }
}

/// Keep the action and its feedback identical in calendar, project and inbox rows.
struct PlanTaskStatusButton: View {
    private typealias Layout = PlanCalendarLayout
    let mark: PlanCalendarMark
    let edit: () -> Void
    let toggle: () -> Void
    var weekly = false

    var body: some View {
        let help = mark.statusHelp
        let size = weekly ? WeekRowStyle.statusSize : Layout.statusSize
        Button(action: mark.canToggle ? toggle : edit) {
            Group {
                if mark.isPending {
                    ProgressView().controlSize(.mini)
                } else if weekly && !mark.item.missing {
                    weeklySymbol
                } else {
                    Image(systemName: mark.glyph)
                        .font(.system(size: Layout.statusSize))
                        .foregroundStyle(mark.symbolTone)
                }
            }
            .frame(width: size, height: size + Layout.secondaryInset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(mark.isPending)
        .accessibilityLabel(help + Layout.separator + mark.item.title)
        .help(help)
    }

    @ViewBuilder private var weeklySymbol: some View {
        switch mark.displayedStatus {
        case .todo:
            Circle().strokeBorder(WeekPlanStyle.waiting, lineWidth: WeekRowStyle.ring)
        case .doing:
            Circle().strokeBorder(WeekPlanStyle.running, lineWidth: WeekRowStyle.ring)
                .overlay {
                    Circle().fill(WeekPlanStyle.running)
                        .padding(WeekRowStyle.coreInset)
                        .mask { HStack(spacing: .zero) { Color.clear; Color.white } }
                }
        case .done, .cancelled:
            Image(systemName: mark.glyph).font(.system(size: WeekRowStyle.statusSize))
                .foregroundStyle(mark.item.status == .done ? WeekPlanStyle.done : WeekPlanStyle.waiting)
        }
    }
}

struct PlanCalendarTaskRow: View {
    @Environment(\.requestAwait) private var requestAwait
    private typealias Layout = PlanCalendarLayout
    @Environment(\.paperStyle) private var paperStyle
    let item: PlanItem
    let today: Date
    let group: PlanGroup
    var projectLabels = PlanProjectLabels()
    let compact: Bool
    let review: Bool
    var weekly = false
    var running = false
    var phase: PlanExecution.Phase?
    var reservations: PlanCalendarReservations? = nil
    let edit: () -> Void
    let toggle: () -> Void
    let reveal: () -> Void
    var omniEnabled = false
    var completion: OmniCompletionAccess = .disabled
    var isContext = false
    var schedule: OmniPlanSchedule?
    var hasDisclosure = false
    var showOrigin = false
    var justCreated = false
    var availability: PlanAvailability = .available
    var estimatedMinutes: Int? = nil
    var isWeeklyFocus = false
    var toggleWeeklyFocus: (() -> Void)? = nil
    var quickReschedule: ((Date?, String) -> Void)? = nil
    var quadrant: PlanQuadrantRowActions? = nil
    var changeProgress: (() -> Void)? = nil
    private var canReveal: Bool { mark.canReveal && (!item.documentKeys.isEmpty || omniEnabled) }
    @UIState private var hovered = false
    private var plain: Bool { paperStyle == .plain }
    private var mark: PlanCalendarMark {
        PlanCalendarMark(item: item, today: today, completion: omniEnabled ? completion : .disabled,
                         running: running, phase: phase)
    }

    var body: some View {
        let gap = plain ? Layout.Plain.taskGap : Layout.taskGap
        HStack(alignment: compact ? .top : .center, spacing: compact ? gap : Layout.columnInset) {
            PlanTaskStatusButton(mark: mark, edit: edit, toggle: toggle, weekly: weekly)
            Button(action: edit) {
                VStack(alignment: .leading, spacing: Layout.secondaryInset) {
                    Text(verbatim: item.title)
                        .font(.system(size: plain ? Layout.Plain.dayTitle : Layout.dayTitle))
                        .foregroundStyle(hovered ? Ink.accent : titleTone)
                        .multilineTextAlignment(.leading)
                        .strikethrough(item.status == .cancelled && !item.missing)
                        .lineLimit(weekly ? WeekPlanStyle.taskTitleLines : Layout.titleLines)
                        .fixedSize(horizontal: false, vertical: true)
                    if let quadrant {
                        quadrant.details
                    } else if compact { compactLabels }
                    else { listLabels }
                }
                .frame(minWidth: .zero, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(justCreated ? Layout.created : "")
            .help(rowHelp)
            if let quadrant {
                quadrant.menu
            } else if !compact || hovered {
                PlanChildButton(item: item)
            }
            if !compact {
                if let due = item.due {
                    Text(due.formatted(PlanDeadline.isDateOnly(item) ? Desktop.dateFormat : TaskPanelLayout.date) + " 截止")
                        .font(.callout).foregroundStyle(Ink.secondary).fixedSize()
                }
                if canReveal {
                    IconButton("arrow.up.right.square", mark.sourceLabel, action: reveal)
                }
                IconButton("ellipsis.circle", Layout.details, action: edit)
            }
        }
        .opacity(availability.isAvailable || item.status == .done ? 1.0 : 0.55)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            if let requestAwait, item.origin == .omniFocus, mark.canToggle, item.status != .done {
                Button(AwaitButton.label) { requestAwait(item) }
            }
            if let quadrant { quadrant.context }
            if !isContext, mark.marker != .past { ProjectHeadingMenu(item: item) }
            PlanInsertionButtons(item: item)
            Button(Layout.details, action: edit)
            if !isContext && !review { PlanCalendarSyncButton(item: item) }
            if weekly, !isContext, item.weekProgressTarget != nil, let changeProgress {
                Button(item.status == .todo ? WeekRowStyle.start : WeekRowStyle.reset, action: changeProgress)
            }
            if mark.canToggle { Button(mark.toggleLabel, action: toggle) }
            if let toggleWeeklyFocus, item.status.countsAsWork, !item.missing {
                Button(isWeeklyFocus ? "取消本周重点" : "设为本周重点", action: toggleWeeklyFocus)
            }
            if let quickReschedule, item.scheduleParts == nil, item.isUnfinished {
                Menu("快速改期") {
                    QuickRescheduleMenuContent(item: item, today: today, onSelect: quickReschedule)
                }
            }
            if canReveal { Button(mark.sourceLabel, action: reveal) }
        }
    }

    private var rowHelp: String {
        var parts = [item.title, item.origin.label]
        if justCreated { parts.append(Layout.created) }
        if let reservations { parts.append(reservations.detail) }
        else if !review, let schedule { parts.append(schedule.fullLabel) }
        if group == .project, item.project != nil { parts.append(mark.path(group, projectLabels: projectLabels)) }
        return parts.joined(separator: Layout.separator)
    }

    private var titleTone: Color {
        item.status == .done || item.status == .cancelled ? Ink.secondary : Ink.primary
    }

    @ViewBuilder private var category: some View {
        ProjectHeadingCaption(item: item)
        if let name = mark.category(group, projectLabels: projectLabels) {
            let path = mark.path(group, projectLabels: projectLabels)
            let badge = weekly ? WeekPlanStyle.badge(for: item, group: group) : nil
            Text(verbatim: name).foregroundStyle(badge?.ink ?? Ink.accent)
                .lineLimit(compact && group == .project ? Layout.projectLines : Layout.secondaryLines)
                .truncationMode(group == .project ? .middle : .tail)
                .padding(.horizontal, Layout.secondaryInset)
                .padding(.vertical, MistLayout.separator)
                .background(badge?.fill ?? (plain ? Ink.selected.opacity(Layout.Plain.tagTint) : Ink.selected),
                            in: RoundedRectangle(cornerRadius: Layout.secondaryInset))
                .help(path).accessibilityLabel(Text(verbatim: path))
        }
    }

    @ViewBuilder private var flags: some View {
        if let reservations {
            Text(reservations.label).monospacedDigit().foregroundStyle(Ink.secondary)
                .help(reservations.detail)
        } else if !review, let label = schedule?.clockLabel ?? item.plannedClock?.label {
            Text(label).monospacedDigit().foregroundStyle(Ink.secondary)
                .help(isContext ? Layout.Outline.contextHelp : schedule?.fullLabel ?? label)
        } else if isContext {
            Text(Layout.Outline.unscheduled).foregroundStyle(Ink.secondary)
        }
        if let minutes = reservations?.minutes ?? estimatedMinutes {
            Text(PlanTimeModel.formatMinutes(minutes))
                .monospacedDigit().foregroundStyle(Ink.secondary)
        }
        if !availability.isAvailable, item.status != .done, let badge = availability.badge() {
            HStack(spacing: 2) {
                if let symbol = availability.symbol { Image(systemName: symbol) }
                Text(badge)
            }
            .foregroundStyle(Ink.secondary)
        }
        if let marker = mark.marker, marker != .group || !hasDisclosure {
            Text(marker.rawValue).foregroundStyle(Ink.secondary)
        }
        if let rule = item.localRepeat {
            Image(systemName: LocalRepeatPolicy.symbol).foregroundStyle(Ink.secondary)
                .help(LocalRepeatPolicy.label(rule)).accessibilityLabel(LocalRepeatPolicy.label(rule))
        }
        if item.extra { Text("临时").foregroundStyle(weekly ? WeekPlanStyle.amber : Layout.amber) }
        if mark.displayedStatus == .doing && !item.missing {
            if weekly { weekBadge(mark.stateLabel, color: WeekPlanStyle.running) }
            else { Text(mark.stateLabel).foregroundStyle(Layout.running) }
        } else if let phase, phase.hasReservationLabel, !item.missing {
            Text(phase.label).foregroundStyle(phase.color)
        } else if item.status == .cancelled && !item.missing {
            Text(mark.stateLabel).foregroundStyle(Ink.secondary)
        }
        if weekly, let days = mark.plannedOverdueDays(isContext: isContext) {
            weekBadge(WeekRowStyle.overdue(days), color: WeekPlanStyle.overdue)
        }
        if let warning = mark.warning {
            Text(weekly && item.isUnfinished ? WeekRowStyle.deadline : warning).foregroundStyle(Layout.amber)
        }
    }

    private func weekBadge(_ label: String, color: Color) -> some View {
        HStack(spacing: Layout.secondaryInset) {
            Circle().fill(color).frame(width: WeekRowStyle.dot, height: WeekRowStyle.dot)
                .accessibilityHidden(true)
            Text(label).foregroundStyle(WeekPlanStyle.secondary)
        }
    }

    @ViewBuilder private var origin: some View {
        if showOrigin {
            Text(item.origin.label).foregroundStyle(Ink.secondary)
                .lineLimit(Layout.secondaryLines).help(item.origin.label)
        }
    }

    private var compactLabels: some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            if weekly {
                WeekTaskLabelFlow {
                    category
                    flags
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Layout.secondaryInset) { category; flags }.fixedSize()
                    VStack(alignment: .leading, spacing: MistLayout.compact) {
                        category
                        flags
                    }
                }
            }
            origin
            if let note = mark.movement(review: review) { Text(note).foregroundStyle(Ink.secondary) }
        }
        .font(.system(size: Layout.timeSize))
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var listLabels: some View {
        HStack(spacing: Layout.taskGap) {
            origin
            category.layoutPriority(-1)
            flags
            if let note = mark.movement(review: review) { Text(note).foregroundStyle(Ink.secondary) }
        }
        .lineLimit(Layout.secondaryLines).font(.callout)
    }
}
