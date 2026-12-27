import AppKit
import SwiftUI

/// A SwiftUI-hosted scroll view can still have a zero-height viewport on
/// the next run loop turn. A one-shot reveal must wait for actual layout.
private final class GanttScrollView: NSScrollView {
    var reveal: ((GanttScrollView) -> Void)? {
        didSet { if reveal != nil { needsLayout = true } }
    }
    let dependencyOverlay = GanttDependencyOverlayView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dependencyOverlay.autoresizingMask = [.width, .height]
        addSubview(dependencyOverlay, positioned: .above, relativeTo: contentView)
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(syncScrollOffset),
                                               name: NSView.boundsDidChangeNotification, object: contentView)
    }

    @objc private func syncScrollOffset() {
        dependencyOverlay.scrollOffsetY = contentView.bounds.minY
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        dependencyOverlay.frame = contentView.frame
        dependencyOverlay.scrollOffsetY = contentView.bounds.minY
        guard let action = reveal, contentView.bounds.height > .zero, contentView.bounds.width > .zero,
              let documentView, documentView.bounds.height > .zero else { return }
        reveal = nil
        action(self)
    }
}

/// One recycled native cell contains the label and the plot. There is only
/// one scroll position, even while a user expands a long task hierarchy.
struct GanttTable: NSViewRepresentable {
    private typealias UI = GanttUI
    let listing: GanttListing
    let colorByProject: Bool
    var showOrigins = false
    var highlightedRow: Int? = nil
    var workloadHighlightedIDs: Set<UUID> = []
    var baselines: [UUID: GanttBaselineMark] = [:]
    var pathMarks: [UUID:GanttCriticalPath.Mark] = [:]
    var dependencyGraph: GanttDependencyGraph? = nil
    var showDependencies = true
    var showSequential = true
    var createProject: ((String) -> Void)? = nil
    var anchor: GanttScrollAnchor? = nil
    var move: ((PlanItem, Date) -> Void)? = nil
    var moveFourWay: ((PlanItem, GanttFourWayTarget) -> Void)? = nil
    var revealDocument: ((PlanItem) -> Void)? = nil
    var regroup: ((PlanItem, String) -> Void)? = nil
    var manageDependencies: ((PlanItem) -> Void)? = nil
    let hideProject: (String) -> Void
    let workAction: (GanttWorkAction, String) -> Void
    let toggleProject: (String) -> Void
    let toggleParent: (UUID) -> Void
    let edit: (PlanItem) -> Void
    @Environment(\.paperStyle) var style
    @Environment(\.colorScheme) var scheme
    @Environment(\.isEnabled) var enabled

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = GanttScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        let table = GanttDragTable()
        table.style = .plain
        table.headerView = nil
        table.usesAutomaticRowHeights = false
        table.rowHeight = UI.row
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.autoresizingMask = [.width]
        let column = NSTableColumn(identifier: UI.cell)
        column.resizingMask = .autoresizingMask
        column.minWidth = .zero
        table.addTableColumn(column)
        scroll.documentView = table
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.setAccessibilityLabel(UI.column)
        table.sizeLastColumnToFit()
        table.reloadData()
        scroll.dependencyOverlay.listing = listing
        scroll.dependencyOverlay.graph = dependencyGraph
        scroll.dependencyOverlay.showDependencies = showDependencies
        scroll.dependencyOverlay.showSequential = showSequential
        anchor?.scroll = scroll
        scrollToHighlight(in: table)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? GanttDragTable else { return }
        let old = context.coordinator.parent
        context.coordinator.parent = self
        if let ganttScroll = scroll as? GanttScrollView {
            ganttScroll.dependencyOverlay.listing = listing
            ganttScroll.dependencyOverlay.graph = dependencyGraph
            ganttScroll.dependencyOverlay.showDependencies = showDependencies
            ganttScroll.dependencyOverlay.showSequential = showSequential
            ganttScroll.dependencyOverlay.scrollOffsetY = ganttScroll.contentView.bounds.minY
            ganttScroll.dependencyOverlay.needsDisplay = true
        }
        if old.listing.id != listing.id || old.colorByProject != colorByProject || old.showOrigins != showOrigins ||
            old.baselines != baselines || old.pathMarks != pathMarks || old.workloadHighlightedIDs != workloadHighlightedIDs ||
            old.dependencyGraph != dependencyGraph || old.showDependencies != showDependencies ||
            (old.createProject == nil) != (createProject == nil) || (old.move == nil) != (move == nil) ||
            (old.moveFourWay == nil) != (moveFourWay == nil) ||
            old.style != style || old.scheme != scheme || old.enabled != enabled {
            table.cancelDrag()
            table.reloadData()
            table.window?.invalidateCursorRects(for: table)
        } else if old.highlightedRow != highlightedRow {
            let indexes = IndexSet([old.highlightedRow, highlightedRow].compactMap { $0 }.filter(listing.lines.indices.contains))
            table.reloadData(forRowIndexes: indexes, columnIndexes: IndexSet(integer: .zero))
        }
        if old.highlightedRow != highlightedRow || old.listing.id != listing.id {
            scrollToHighlight(in: table)
        }
    }

    private func scrollToHighlight(in table: NSTableView) {
        guard let scroll = table.enclosingScrollView as? GanttScrollView else { return }
        guard let row = highlightedRow, listing.lines.indices.contains(row) else {
            scroll.reveal = nil
            return
        }
        // Mounting a new scroll view and revealing a row are separate updates.
        // Restore only after the replacement table has its real clip height
        // and the position of the correct task has been resolved.
        let token = listing.id
        scroll.reveal = { [weak anchor] scroll in
            guard let table = scroll.documentView as? NSTableView,
                  let parent = (table.dataSource as? Coordinator)?.parent,
                  parent.listing.id == token, parent.highlightedRow == row else { return }
            let clip = scroll.contentView
            if let anchor, anchor.scroll === scroll, case .task(let task, _) = parent.listing.lines[row],
               anchor.restoringTask == task.id {
                if let offset = anchor.restore, offset.isFinite {
                    let y = min(offset, max(.zero, table.bounds.height - clip.bounds.height))
                    clip.scroll(to: CGPoint(x: .zero, y: max(.zero, y)))
                    scroll.reflectScrolledClipView(clip)
                }
                anchor.clear()
            }
            let rect = table.rect(ofRow: row), visible = clip.bounds
            if rect.minY < visible.minY || rect.maxY > visible.maxY { table.scrollRowToVisible(row) }
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let table = scroll.documentView as? GanttDragTable else { return }
        table.cancelDrag()
        table.delegate = nil
        table.dataSource = nil
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        var parent: GanttTable
        init(_ parent: GanttTable) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.listing.lines.count }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard parent.listing.lines.indices.contains(row) else { return nil }
            let line = parent.listing.lines[row]
            let tone = GanttPalette.block(for: line, colorByProject: parent.colorByProject)
            let visibleIDs = parent.listing.visibleTaskIDs
            var dependencySummary = ""
            var pathMark: GanttCriticalPath.Mark?
            let baseline: GanttBaselineMark?
            let hiddenPreds: Int
            let workloadMatch: Bool
            if case .task(let itemRow, _) = line {
                baseline = parent.baselines[itemRow.id]
                pathMark = parent.pathMarks[itemRow.id]
                if parent.showDependencies, let graph = parent.dependencyGraph {
                    let before = graph.incoming[itemRow.id]?.count ?? .zero
                    let after = graph.outgoing[itemRow.id]?.count ?? .zero
                    if before > .zero || after > .zero {
                        dependencySummary = "，前置 \(before) 项，后续 \(after) 项"
                    }
                }
                hiddenPreds = parent.showDependencies
                    ? (parent.dependencyGraph?.hiddenPredecessorCount(for: itemRow.id, visibleIDs: visibleIDs) ?? 0)
                    : 0
                workloadMatch = parent.workloadHighlightedIDs.contains(itemRow.id)
            } else {
                baseline = nil
                hiddenPreds = 0
                workloadMatch = false
            }
            let content = GanttHostedRow(line: line, period: parent.listing.period, tone: tone,
                                         style: parent.style, scheme: parent.scheme, enabled: parent.enabled,
                                         showOrigins: parent.showOrigins,
                                         highlighted: parent.highlightedRow == row || workloadMatch,
                                         baseline: baseline,
                                         hiddenPredecessors: hiddenPreds,
                                         createProject: parent.createProject,
                                         move: parent.move, moveFourWay: parent.moveFourWay,
                                         dependencySummary: dependencySummary, pathMark: pathMark,
                                         revealDocument: parent.revealDocument,
                                         manageDependencies: parent.manageDependencies,
                                         hideProject: parent.hideProject,
                                         workAction: parent.workAction,
                                         toggleProject: parent.toggleProject, toggleParent: parent.toggleParent,
                                         edit: parent.edit)
            if let host = tableView.makeView(withIdentifier: UI.cell, owner: nil) as? NSHostingView<GanttHostedRow> {
                host.rootView = content
                return host
            }
            let host = NSHostingView(rootView: content)
            host.sizingOptions = []
            host.identifier = UI.cell
            return host
        }
    }
}

private struct GanttHostedRow: View {
    private typealias UI = GanttUI
    let line: GanttLine
    let period: GanttPeriod
    let tone: Color
    let style: PaperStyle
    let scheme: ColorScheme
    let enabled: Bool
    @UIState private var hovered = false
    let showOrigins: Bool
    let highlighted: Bool
    let baseline: GanttBaselineMark?
    let hiddenPredecessors: Int
    let createProject: ((String) -> Void)?
    let move: ((PlanItem, Date) -> Void)?
    let moveFourWay: ((PlanItem, GanttFourWayTarget) -> Void)?
    let dependencySummary: String
    let pathMark: GanttCriticalPath.Mark?
    let revealDocument: ((PlanItem) -> Void)?
    let manageDependencies: ((PlanItem) -> Void)?
    let hideProject: (String) -> Void
    let workAction: (GanttWorkAction, String) -> Void
    let toggleProject: (String) -> Void
    let toggleParent: (UUID) -> Void
    let edit: (PlanItem) -> Void

    var body: some View {
        GeometryReader { proxy in
            let left = UI.labelWidth(proxy.size.width)
            switch line {
            case .project(let project, let folded):
                Button { toggleProject(project.id) } label: {
                    HStack(spacing: .zero) {
                        HStack(spacing: MistLayout.compact) {
                            arrow(folded)
                            Image(systemName: UI.parentIcon).foregroundStyle(tone)
                            Text(verbatim: project.title).lineLimit(1).truncationMode(.head)
                            if project.linkedDocumentCount > .zero {
                                HStack(spacing: 2) {
                                    Image(systemName: "doc.text")
                                    if project.linkedDocumentCount > 1 { Text("\(project.linkedDocumentCount)") }
                                }
                                .font(.caption2).foregroundStyle(Ink.secondary)
                                .help("已关联 \(project.linkedDocumentCount) 篇文档")
                            }
                            Spacer(minLength: .zero)
                            if createProject != nil { Color.clear.frame(width: UI.iconWidth) }
                            VStack(spacing: UI.textGap) {
                                Text(UI.fraction(project.finished, project.total))
                                    .monospacedDigit().foregroundStyle(Ink.primary)
                                    .lineLimit(1).minimumScaleFactor(PlannerLayout.periodScale)
                                if project.total > .zero {
                                    GeometryReader { bounds in
                                        let ratio = CGFloat(project.finished) / CGFloat(project.total)
                                        Capsule().fill(Ink.secondary.opacity(UI.trackOpacity))
                                        Capsule().fill(tone).frame(width: bounds.size.width * ratio)
                                    }.frame(height: UI.progressHeight).padding(.horizontal, UI.innerInset)
                                }
                            }
                            .frame(width: UI.rollupWidth)
                        }
                        .padding(.horizontal, UI.innerInset).frame(width: left)
                        GanttTimeline(period: period, line: line, tone: GanttPalette.summary)
                    }
                    .font(.callout.weight(.semibold)).background(GanttPalette.group).contentShape(Rectangle())
                }
                .help(project.title + PlanReport.Format.newline + UI.progressHint)
                .contextMenu {
                    if GanttVisibility.canHide(project.id) {
                        Button(GanttVisibilityUI.hideHere) { hideProject(project.id) }
                        Divider()
                        Button(GanttWorkAction.project.rawValue) { workAction(.project, project.id) }
                        Button(GanttWorkAction.folder.rawValue) { workAction(.folder, project.id) }
                            .disabled(project.folderID == nil)
                        Button(GanttWorkAction.preview.rawValue) { workAction(.preview, project.id) }
                    }
                }
                .accessibilityLabel((folded ? UI.open : UI.close) + project.title)
                .accessibilityValue(UI.fraction(project.finished, project.total))
                if let createProject {
                    let offset = left - UI.rollupWidth - UI.innerInset - MistLayout.compact - UI.iconWidth
                    Button { createProject(project.id) } label: {
                        Image(systemName: UI.createIcon).font(.callout.weight(.medium))
                            .foregroundStyle(Ink.accent)
                            .frame(width: UI.iconWidth, height: ControlLayout.height).contentShape(Rectangle())
                    }
                    .help(UI.createInProject + project.title)
                    .accessibilityLabel(Text(verbatim: UI.createInProject + project.title))
                    .offset(x: offset, y: (UI.row - ControlLayout.height) * UI.mid)
                }
            case .task(let row, let folded):
                let indent = UI.innerInset + CGFloat(min(row.depth, UI.maxIndents)) * UI.labelIndent
                let mark = PlanCalendarMark(item: row.item, today: period.focus)
                let hint = detail(row) + (pathMark.map { " · " + $0.detail } ?? "")
                HStack(spacing: .zero) {
                    if row.hasChildren {
                        Button { toggleParent(row.id) } label: { arrow(folded) }
                            .accessibilityLabel((folded ? UI.open : UI.close) + row.item.title)
                    } else {
                        Color.clear.frame(width: UI.iconWidth)
                    }
                    Button { edit(row.item) } label: {
                        HStack(spacing: .zero) {
                            HStack(spacing: UI.innerInset) {
                                Image(systemName: row.overdue || row.conflict ? UI.alert : mark.glyph)
                                    .foregroundStyle(row.overdue || row.conflict ? PlanCalendarLayout.amber : mark.symbolTone)
                                VStack(alignment: .leading, spacing: UI.textGap) {
                                    HStack(spacing: MistLayout.compact) {
                                        Text(verbatim: row.item.title)
                                            .font(.body.weight(row.hasChildren ? .semibold : .regular)).lineLimit(1)
                                        if let pathMark {
                                            Text(verbatim: pathMark.label).font(.caption2.weight(.semibold))
                                                .foregroundStyle(Ink.accent).fixedSize()
                                        }
                                        if showOrigins {
                                            Text(row.item.origin.label)
                                                .font(.caption2).foregroundStyle(Ink.secondary)
                                                .padding(.horizontal, MistLayout.compact)
                                                .padding(.vertical, UI.tick)
                                                .background(Ink.wash, in: RoundedRectangle(cornerRadius: UI.blockInset))
                                                .fixedSize()
                                        }
                                    }
                                    Text(subtitle(row)).font(.caption).lineLimit(1).monospacedDigit()
                                        .foregroundStyle((row.overdue || row.conflict || row.scheduleSpan?.overrunsDue == true)
                                                         ? PlanCalendarLayout.amber : Ink.secondary)
                                }
                            }
                            .padding(.trailing, UI.innerInset + (row.linkedDocumentCount > .zero ? UI.materialWidth : .zero))
                            .frame(width: max(.zero, left - indent - UI.iconWidth), alignment: .leading)
                            GanttTimeline(period: period, line: line, tone: tone, movable: enabled && move != nil,
                                          baseline: baseline, hiddenPredecessors: hiddenPredecessors)
                        }.contentShape(Rectangle())
                    }
                    .help(hint)
                    .accessibilityLabel(Text(verbatim: row.item.title))
                    .accessibilityValue(Text(verbatim: hint + dependencySummary))
                    .accessibilityHint(UI.task)
                    .accessibilityAddTraits(highlighted ? .isSelected : [])
                    .modifier(GanttKeyControls(row: row, move: enabled && period.zoom != .month ? moveFourWay : nil,
                                               dependencies: enabled ? manageDependencies : nil))
                    .modifier(GanttMoveMenu(row: row, move: enabled ? move : nil,
                                            manageDependencies: enabled ? manageDependencies : nil))
                    .overlay(alignment: .leading) {
                        if row.linkedDocumentCount > .zero, let revealDocument {
                            Button {
                                if row.linkedDocumentCount > 1 { edit(row.item) }
                                else { revealDocument(row.item) }
                            } label: {
                                Label("\(row.linkedDocumentCount)", systemImage: "doc.text")
                                    .labelStyle(.titleAndIcon).font(.caption).foregroundStyle(Ink.accent)
                                    .frame(width: UI.materialWidth, height: ControlLayout.height)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("查看 \(row.linkedDocumentCount) 篇资料")
                            .help("查看关联资料")
                            .offset(x: max(.zero, left - indent - UI.iconWidth - UI.materialWidth))
                        }
                    }
                }
                .padding(.leading, indent)
            }
        }
        .buttonStyle(.plain).foregroundStyle(Ink.primary)
        .contentShape(Rectangle())
        .background(highlighted ? Ink.selected : .clear)
        .overlay(alignment: .leading) {
            if highlighted { Ink.accent.frame(width: UI.highlightWidth).allowsHitTesting(false) }
        }
        .onHover { hovered = $0 }
        .overlay {
            if enabled && hovered { tone.opacity(UI.hoverOpacity).allowsHitTesting(false) }
        }
        .overlay(alignment: .bottom) { Ink.edge.opacity(UI.gridOpacity).frame(height: UI.tick).allowsHitTesting(false) }
        .environment(\.paperStyle, style).environment(\.colorScheme, scheme)
        .disabled(!enabled)
    }

    private func arrow(_ folded: Bool) -> some View {
        Image(systemName: folded ? UI.closed : UI.expanded)
            .font(.caption.weight(.medium)).foregroundStyle(Ink.secondary)
            .frame(width: UI.iconWidth, height: ControlLayout.height).contentShape(Rectangle())
    }

    private func subtitle(_ row: GanttProjection.Row) -> String {
        let state: String
        if row.isMilestone { state = "里程碑" }
        else if row.conflict { state = UI.conflict }
        else if row.scheduleSpan?.overrunsDue == true { state = "预计超期" }
        else if row.overdue { state = UI.overdue }
        else { state = row.item.status.label }
        var dates = row.inherited ? UI.follows : ""
        if let plan = row.planned { dates += UI.shortDate(plan) }
        if let span = row.scheduleSpan, !span.isMilestone, span.durationDays > 1 {
            dates += " (\(span.durationDays)天)"
        }
        if let due = row.item.due {
            if let planned = row.planned {
                if !PlanPolicy.calendar.isDate(planned, inSameDayAs: due) {
                    dates += (row.conflict ? UI.separator + UI.due : UI.range) + UI.shortDate(due)
                }
            } else {
                dates = UI.due + UI.shortDate(due)
            }
        }
        if dates.isEmpty { dates = row.item.completed.map(UI.shortDate) ?? UI.unscheduled }
        return state + UI.separator + dates
    }

    private func detail(_ row: GanttProjection.Row) -> String {
        var fields = [row.item.title, row.item.origin.label, row.item.status.label]
        if enabled, row.canMove, move != nil {
            if period.zoom != .month && !row.conflict, let day = row.planned, period.position(of: day) != nil {
                fields.append(GanttDragUI.handleHint)
            }
            fields.append(GanttDragUI.hint)
        }
        if row.conflict { fields.append(UI.conflictHelp) }
        if row.overdue { fields.append(UI.overdue) }
        if let date = row.planned { fields.append((row.inherited ? UI.follows : UI.plan) + PlanReport.Format.date(date)) }
        if let date = row.item.due { fields.append(UI.due + PlanReport.Format.date(date, time: true)) }
        if let date = row.item.completed { fields.append(UI.done + PlanReport.Format.date(date, time: true)) }
        if row.planned == nil && row.item.due == nil { fields.append(UI.noDate) }
        return fields.joined(separator: PlanReport.Format.newline)
    }
}

private struct GanttMoveMenu: ViewModifier {
    let row: GanttProjection.Row
    let move: ((PlanItem, Date) -> Void)?
    let manageDependencies: ((PlanItem) -> Void)?

    @ViewBuilder func body(content: Content) -> some View {
        if let move, row.canMove, let day = row.item.planned {
            content
                .contextMenu {
                    PlanInsertionButtons(item: row.item)
                    Button(GanttDragUI.menu) { move(row.item, day) }
                    if let manageDependencies, row.item.status.countsAsWork {
                        Button("管理前置依赖…") { manageDependencies(row.item) }
                    }
                }
                .accessibilityAction(named: Text(GanttDragUI.menu)) { move(row.item, day) }
                .onKeyPress(keys: [.return], phases: .down) { press in
                    guard press.modifiers == .control else { return .ignored }
                    move(row.item, day)
                    return .handled
                }
        } else {
            content.contextMenu {
                PlanInsertionButtons(item: row.item)
                if let manageDependencies, row.item.status.countsAsWork {
                    Button("管理前置依赖…") { manageDependencies(row.item) }
                }
            }
        }
    }
}
