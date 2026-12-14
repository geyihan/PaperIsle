import AppKit
import SwiftUI

/// One recycled native cell contains the label and the plot. There is only
/// one scroll position, even while a user expands a long task hierarchy.
struct GanttTable: NSViewRepresentable {
    private typealias UI = GanttUI
    let listing: GanttListing
    let colorByProject: Bool
    let toggleProject: (String) -> Void
    let toggleParent: (UUID) -> Void
    let edit: (PlanItem) -> Void
    @Environment(\.paperStyle) private var style
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        let table = NSTableView()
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
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let old = context.coordinator.parent
        context.coordinator.parent = self
        if old.listing.id != listing.id || old.colorByProject != colorByProject ||
            old.style != style || old.scheme != scheme || old.enabled != enabled {
            table.reloadData()
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let table = scroll.documentView as? NSTableView else { return }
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
            let content = GanttHostedRow(line: line, period: parent.listing.period, tone: tone,
                                         style: parent.style, scheme: parent.scheme, enabled: parent.enabled,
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
                            Spacer(minLength: .zero)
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
                .accessibilityLabel((folded ? UI.open : UI.close) + project.title)
                .accessibilityValue(UI.fraction(project.finished, project.total))
            case .task(let row, let folded):
                let indent = UI.innerInset + CGFloat(min(row.depth, UI.maxIndents)) * UI.labelIndent
                let mark = PlanCalendarMark(item: row.item, today: period.focus)
                let hint = detail(row)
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
                                    Text(verbatim: row.item.title).font(.body.weight(row.hasChildren ? .semibold : .regular)).lineLimit(1)
                                    Text(subtitle(row)).font(.caption).lineLimit(1).monospacedDigit()
                                        .foregroundStyle(row.overdue || row.conflict ? PlanCalendarLayout.amber : Ink.secondary)
                                }
                            }
                            .padding(.trailing, UI.innerInset)
                            .frame(width: max(.zero, left - indent - UI.iconWidth), alignment: .leading)
                            GanttTimeline(period: period, line: line, tone: tone)
                        }.contentShape(Rectangle())
                    }
                    .help(hint)
                    .accessibilityLabel(Text(verbatim: row.item.title))
                    .accessibilityValue(Text(verbatim: hint))
                    .accessibilityHint(UI.task)
                }
                .padding(.leading, indent)
            }
        }
        .buttonStyle(.plain).foregroundStyle(Ink.primary)
        .contentShape(Rectangle())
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
        let state = row.conflict ? UI.conflict : (row.overdue ? UI.overdue : row.item.status.label)
        var dates = row.inherited ? UI.follows : ""
        if let plan = row.planned { dates += UI.shortDate(plan) }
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
        var fields = [row.item.title, row.item.status.label]
        if row.conflict { fields.append(UI.conflictHelp) }
        if row.overdue { fields.append(UI.overdue) }
        if let date = row.planned { fields.append((row.inherited ? UI.follows : UI.plan) + PlanReport.Format.date(date)) }
        if let date = row.item.due { fields.append(UI.due + PlanReport.Format.date(date, time: true)) }
        if let date = row.item.completed { fields.append(UI.done + PlanReport.Format.date(date, time: true)) }
        if row.planned == nil && row.item.due == nil { fields.append(UI.noDate) }
        return fields.joined(separator: PlanReport.Format.newline)
    }
}
