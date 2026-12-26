import SwiftUI

/// Keep day differences in the same local calendar as the summary, including
/// across daylight-saving transitions. A due time is distinct from a work day.
struct PlanCalendarMark {
    private typealias Layout = PlanCalendarLayout
    let item: PlanItem
    let today: Date
    var completion: OmniCompletionAccess = .disabled

    private var calendar: Calendar { PlanPolicy.calendar }

    var marker: OmniCompletionAccess.Marker? { completion.marker(item) }
    var isPending: Bool { item.origin == .omniFocus && completion.pending == item.id }
    var canToggle: Bool {
        if item.origin == .omniFocus { return completion.allows(item) }
        return item.status != .cancelled && !item.missing
    }
    var canReveal: Bool { !item.documentKeys.isEmpty || (item.remoteID != nil && !item.missing) }
    var glyph: String {
        if item.missing { return "questionmark.circle" }
        switch item.status {
        case .todo: return "circle"
        case .doing: return "circle.lefthalf.filled"
        case .done: return "checkmark.circle.fill"
        case .cancelled: return "minus.circle"
        }
    }

    var symbolTone: Color {
        guard !item.missing else { return Layout.amber }
        switch item.status {
        case .todo, .cancelled: return Ink.secondary
        case .doing: return Layout.running
        case .done: return Ink.completion
        }
    }

    var stateLabel: String { item.missing ? "来源未找到" : item.status.label }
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
              let original = item.original ?? item.planned else { return nil }
        return max(.zero, calendar.dateComponents([.day], from: calendar.startOfDay(for: original),
                                                  to: calendar.startOfDay(for: completion)).day ?? .zero)
    }

    var warning: String? {
        if item.missing { return stateLabel }
        switch item.status {
        case .done:
            if item.completed == nil { return "完成时间未知" }
            if let lateDays, lateDays > .zero { return "晚 \(lateDays) 天" }
            if let due = item.due, let completed = item.completed, completed > due { return "逾期完成" }
        case .todo, .doing:
            if let due = item.due, due < today { return "已逾期" }
        case .cancelled: return nil
        }
        return nil
    }
}

/// Keep the action and its feedback identical in calendar, project and inbox rows.
struct PlanTaskStatusButton: View {
    private typealias Layout = PlanCalendarLayout
    let mark: PlanCalendarMark
    let edit: () -> Void
    let toggle: () -> Void

    var body: some View {
        let help = mark.statusHelp
        Button(action: mark.canToggle ? toggle : edit) {
            Group {
                if mark.isPending {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: mark.glyph)
                        .font(.system(size: Layout.statusSize))
                        .foregroundStyle(mark.symbolTone)
                }
            }
            .frame(width: Layout.statusSize, height: Layout.statusSize + Layout.secondaryInset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(mark.isPending)
        .accessibilityLabel(help + Layout.separator + mark.item.title)
        .help(help)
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
    var enterFocus: (() -> Void)? = nil
    var quickReschedule: ((Date?, String) -> Void)? = nil
    var quadrant: PlanQuadrantRowActions? = nil
    private var canReveal: Bool { mark.canReveal && (!item.documentKeys.isEmpty || omniEnabled) }
    @UIState private var hovered = false
    private var plain: Bool { paperStyle == .plain }
    private var mark: PlanCalendarMark {
        PlanCalendarMark(item: item, today: today, completion: omniEnabled ? completion : .disabled)
    }

    var body: some View {
        let gap = plain ? Layout.Plain.taskGap : Layout.taskGap
        HStack(alignment: compact ? .top : .center, spacing: compact ? gap : Layout.columnInset) {
            PlanTaskStatusButton(mark: mark, edit: edit, toggle: toggle)
            Button(action: edit) {
                VStack(alignment: .leading, spacing: Layout.secondaryInset) {
                    Text(verbatim: item.title)
                        .font(.system(size: plain ? Layout.Plain.dayTitle : Layout.dayTitle))
                        .foregroundStyle(hovered ? Ink.accent : titleTone)
                        .multilineTextAlignment(.leading)
                        .strikethrough(item.status == .cancelled && !item.missing)
                        .lineLimit(Layout.titleLines)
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
                    Text(due.formatted(TaskPanelLayout.date) + " 截止")
                        .font(.callout).foregroundStyle(Ink.secondary).fixedSize()
                }
                if canReveal {
                    IconButton("arrow.up.right.square", mark.sourceLabel, action: reveal)
                }
                if let enterFocus, item.status != .done, !item.missing {
                    IconButton("scope", "进入专注", action: enterFocus)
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
            PlanInsertionButtons(item: item)
            Button(Layout.details, action: edit)
            if mark.canToggle { Button(mark.toggleLabel, action: toggle) }
            if let enterFocus, item.status != .done, !item.missing {
                Button("进入专注", action: enterFocus)
            }
            if let toggleWeeklyFocus, item.status.countsAsWork, !item.missing {
                Button(isWeeklyFocus ? "取消本周重点" : "设为本周重点", action: toggleWeeklyFocus)
            }
            if let quickReschedule, item.status == .todo || item.status == .doing, !item.missing {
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
        if !review, let schedule { parts.append(schedule.fullLabel) }
        if group == .project, item.project != nil { parts.append(mark.path(group, projectLabels: projectLabels)) }
        return parts.joined(separator: Layout.separator)
    }

    private var titleTone: Color {
        item.status == .done || item.status == .cancelled ? Ink.secondary : Ink.primary
    }

    @ViewBuilder private var category: some View {
        if let name = mark.category(group, projectLabels: projectLabels) {
            let path = mark.path(group, projectLabels: projectLabels)
            Text(verbatim: name).foregroundStyle(Ink.accent)
                .lineLimit(compact && group == .project ? Layout.projectLines : Layout.secondaryLines)
                .truncationMode(group == .project ? .middle : .tail)
                .padding(.horizontal, Layout.secondaryInset)
                .padding(.vertical, MistLayout.separator)
                .background(plain ? Ink.selected.opacity(Layout.Plain.tagTint) : Ink.selected,
                            in: RoundedRectangle(cornerRadius: Layout.secondaryInset))
                .help(path).accessibilityLabel(Text(verbatim: path))
        }
    }

    @ViewBuilder private var flags: some View {
        if !review, let label = schedule?.clockLabel ?? item.plannedClock?.label {
            Text(label).monospacedDigit().foregroundStyle(Ink.secondary)
                .help(isContext ? Layout.Outline.contextHelp : schedule?.fullLabel ?? label)
        } else if isContext {
            Text(Layout.Outline.unscheduled).foregroundStyle(Ink.secondary)
        }
        if let estimatedMinutes {
            Text(PlanTimeModel.formatMinutes(estimatedMinutes))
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
        if item.extra { Text("临时").foregroundStyle(Layout.amber) }
        if item.status == .doing && !item.missing {
            Text(item.status.label).foregroundStyle(Layout.running)
        } else if item.status == .cancelled && !item.missing {
            Text(item.status.label).foregroundStyle(Ink.secondary)
        }
        if let warning = mark.warning { Text(warning).foregroundStyle(Layout.amber) }
    }

    @ViewBuilder private var origin: some View {
        if showOrigin {
            Text(item.origin.label).foregroundStyle(Ink.secondary)
                .lineLimit(Layout.secondaryLines).help(item.origin.label)
        }
    }

    private var compactLabels: some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Layout.secondaryInset) { category; flags }.fixedSize()
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    category
                    flags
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
