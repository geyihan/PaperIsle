import SwiftUI
import CoreTransferable

// Sharing the UTI preserves registration, while a distinct envelope prevents a
// quadrant drag from being mistaken for a week-view scheduling command.
struct PlanQuadrantTransfer: Codable, Transferable {
    let quadrantTask: PlanDragPayload
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .paperIslePlanSchedule).visibility(.ownProcess)
    }
}

extension PlanQuadrant {
    var tint: Color {
        switch self {
        case .q1: .red
        case .q2: .orange
        case .q3: .blue
        case .q4: .green
        }
    }
}

struct PlanQuadrantCard: View {
    enum Labels {
        static let display = "分组与显示"
        static let saveDisplay = "保存当前显示为默认"
        static let restoreDisplay = "恢复本次查看默认"
        static let empty = "没有任务"
        static let createTask = "新建任务"
        static let openSettings = "打开显示设置"
        static let hiddenUndated = "无日期任务会被当前日期范围隐藏。"
        static let hiddenDated = "安排日期后，任务将不再显示在「无日期」中。"
        static func schedule(_ day: Date, today: Date) -> String {
            if PlanPolicy.calendar.isDate(day, inSameDayAs: today) { return PlannerCardUI.scheduleToday }
            return "安排在 \(day.formatted(Desktop.dateFormat.year()))"
        }
    }

    private enum Layout {
        static let badge: CGFloat = 22
        static let header: CGFloat = 38
        static let icon: CGFloat = 24
        static let groupHeight: CGFloat = 26
        static let outline: CGFloat = 2
        static let inset: CGFloat = 12
        static let indentStep: CGFloat = 10
        static let maxIndentDepth = 4
        static let disclosure: CGFloat = 16
        static let disclosureGap: CGFloat = 2
        static let tint = 0.07
        static let muted = 0.72
        static let single = 1
    }
    let quadrant: PlanQuadrant?
    let sections: [PlanQuadrantSection]
    let count: Int
    let issue: String?
    let canCreate: Bool
    let showInline: Bool
    let create: () -> Void
    let configure: () -> Void
    let drop: (PlanDragPayload) -> Bool
    let taskRow: (PlanQuadrantProjection.Row) -> AnyView
    struct Position: Equatable {
        var toggled = Set<String>()
        var folded = Set<UUID>()
        var top: UUID?
        var revealed: PlannerCardTarget?

        mutating func reveal(_ id: UUID, in card: PlanQuadrantPage.Card) {
            for section in card.sections {
                guard let index = section.rows.firstIndex(where: { $0.id == id }) else { continue }
                if section.completed { toggled.insert(section.id) } else { toggled.remove(section.id) }
                var depth = section.rows[index].depth
                if depth > .zero && !folded.isEmpty {
                    for row in section.rows[..<index].reversed() where row.depth < depth {
                        folded.remove(row.id)
                        depth = row.depth
                        if depth == .zero { break }
                    }
                }
                top = id
                return
            }
        }
    }
    @Binding var position: Position
    var dateFiltered = false
    var undatedOnly = false
    var createDated: (() -> Void)?
    var dateTitle = PlannerCardUI.scheduleToday
    @UIState private var targeted = false

    private var title: String { quadrant?.title ?? PlanQuadrantUI.unassigned }
    private var tint: Color { quadrant?.tint ?? Ink.accent }
    private var label: String { (quadrant.map { $0.numeral + " " } ?? "") + title + "，\(count) 项未完成" }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: MistLayout.sidebarRadius, style: .continuous) }

    private func rowIndent(for row: PlanQuadrantProjection.Row) -> CGFloat {
        CGFloat(min(max(row.depth, 0), Layout.maxIndentDepth)) * Layout.indentStep
    }

    private func disclosureLabel(for row: PlanQuadrantProjection.Row, folded: Bool) -> String {
        let action = folded ? "展开" : "收起"
        return row.item.title.isEmpty ? "\(action)子任务" : "\(action)\(row.item.title)的子任务"
    }

    @ViewBuilder
    private func rowContent(_ row: PlanQuadrantProjection.Row, indent: CGFloat) -> some View {
        if row.hasChildren {
            let folded = position.folded.contains(row.id)
            HStack(spacing: Layout.disclosureGap) {
                Button {
                    if position.folded.contains(row.id) {
                        position.folded.remove(row.id)
                    } else {
                        position.folded.insert(row.id)
                    }
                } label: {
                    Image(systemName: folded ? "chevron.right" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Ink.secondary)
                        .frame(width: Layout.disclosure, height: Layout.disclosure)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(disclosureLabel(for: row, folded: folded))
                .accessibilityValue(folded ? "已收起" : "已展开")
                taskRow(row)
            }
            .padding(.leading, indent)
        } else if indent > .zero {
            taskRow(row).padding(.leading, indent + Layout.disclosure + Layout.disclosureGap)
        } else {
            taskRow(row)
        }
    }

    var body: some View {
        VStack(spacing: .zero) {
            heading
            if let issue {
                Button(action: configure) {
                    Label(issue + " · 点击配置", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(Ink.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain).padding(.bottom, MistLayout.gap)
            }
            if showInline, let inline {
                DateHint(entry: inline.entry, dateFiltered: dateFiltered, undatedOnly: undatedOnly)
                    .font(.caption).foregroundStyle(Ink.secondary)
                InlineTaskRow(inline, compact: true).id(inline.entry.id)
            }
            if sections.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: .zero, pinnedViews: [.sectionHeaders]) {
                        ForEach(sections) { section in
                            let closed = section.completed != position.toggled.contains(section.id)
                            SwiftUI.Section {
                                if !closed {
                                    ForEach(section.visibleRows(folded: position.folded)) { row in
                                        let indent = rowIndent(for: row)
                                        rowContent(row, indent: indent)
                                            .opacity(section.completed ? Layout.muted : 1)
                                            .id(row.id)
                                        Divider().padding(.leading, Layout.icon + indent)
                                    }
                                }
                            } header: {
                                if let title = section.title { disclosure(title, section, closed) }
                            }
                        }
                    }.scrollTargetLayout()
                }.scrollPosition(id: $position.top, anchor: .top)
            }
        }
        .padding(.horizontal, Layout.inset)
        .padding(.vertical, MistLayout.gap)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Ink.sheet, in: shape)
        .overlay {
            shape.fill(targeted ? tint.opacity(Layout.tint) : Color.clear)
                .overlay(shape.strokeBorder(targeted ? tint : Ink.edge,
                                             lineWidth: targeted ? Layout.outline : MistLayout.rim))
                .allowsHitTesting(false)
        }
        .contentShape(shape)
        .dropDestination(for: PlanQuadrantTransfer.self) { values, _ in
            guard issue == nil, values.count == Layout.single, let payload = values.first else { return false }
            return drop(payload.quadrantTask)
        } isTargeted: { targeted = $0 && issue == nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    @Environment(\.inlineTask) private var inline

    private struct DateHint: View {
        @ObservedObject var entry: InlineTaskEntry
        let dateFiltered: Bool
        let undatedOnly: Bool

        var body: some View {
            let dated = entry.draft.planned != nil || entry.draft.due != nil
            if dateFiltered && !dated { Text(Labels.hiddenUndated) }
            else if undatedOnly && dated { Text(Labels.hiddenDated) }
        }
    }

    private var emptyState: some View {
        VStack(spacing: MistLayout.gap) {
            Text(Labels.empty).foregroundStyle(Ink.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: MistLayout.gap) { emptyActions }
                VStack(spacing: MistLayout.gap) { emptyActions }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var emptyActions: some View {
        if quadrant != nil && canCreate && issue == nil {
            Button(Labels.createTask, action: create)
                .disabled(inline != nil)
                .accessibilityLabel("新建" + title + "任务")
        }
        Button(Labels.openSettings, action: configure)
            .disabled(inline != nil)
            .accessibilityLabel(PlanQuadrantUI.settings)
    }

    private var addIcon: some View {
        Image(systemName: PlannerCardUI.add).frame(width: Layout.icon, height: Layout.icon)
    }

    private var heading: some View {
        HStack(spacing: MistLayout.gap) {
            if let quadrant {
                Text(quadrant.numeral).font(.system(.caption, design: .serif, weight: .bold))
                    .foregroundStyle(.white).frame(width: Layout.badge, height: Layout.badge)
                    .background(tint, in: Circle()).accessibilityHidden(true)
            }
            Text(title).font(.headline).foregroundStyle(tint).lineLimit(1).accessibilityAddTraits(.isHeader)
            Text(String(count)).monospacedDigit().foregroundStyle(Ink.secondary)
            Spacer(minLength: .zero)
            if quadrant != nil {
                Group {
                    if let createDated {
                        Menu {
                            Button(dateTitle, action: createDated)
                            Button(PlannerCardUI.onlyGrade, action: create)
                        } label: { addIcon }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    } else {
                        Button(action: create) { addIcon }
                    }
                }
                .disabled(!canCreate || issue != nil || inline != nil)
                .accessibilityLabel("新建" + title + "任务").help("新建" + title + "任务")
            }
            Button(action: configure) {
                Image(systemName: "ellipsis").frame(width: Layout.icon, height: Layout.icon)
            }.disabled(inline != nil).help(PlanQuadrantUI.settings).accessibilityLabel(PlanQuadrantUI.settings)
        }.frame(height: Layout.header).buttonStyle(.plain)
    }

    private func disclosure(_ title: String, _ section: PlanQuadrantSection, _ closed: Bool) -> some View {
        Button {
            if !position.toggled.insert(section.id).inserted { position.toggled.remove(section.id) }
        } label: {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: closed ? "chevron.right" : "chevron.down").font(.caption)
                Text(verbatim: title).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(String(section.rows.count)).font(.callout).foregroundStyle(Ink.secondary).monospacedDigit()
                Spacer(minLength: .zero)
            }.frame(height: Layout.groupHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(title).accessibilityValue(closed ? "已折叠" : "已展开")
        .background(Ink.sheet)
    }
}
