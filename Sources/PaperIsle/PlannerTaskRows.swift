import SwiftUI
import IsleCore
import OSLog

/// Synthetic headings must never override scroll targets for real tasks
/// that also appear in another part of the same scroll view.
private enum PlannerRowKey: Hashable {
    case heading(UUID), task(UUID)
}

private extension TaskBoardOutline.Row {
    var plannerKey: PlannerRowKey { title == nil ? .task(id) : .heading(id) }
}

private enum PlannerDisclosure {
    static let open = "chevron.down", closed = "chevron.right"
    static let expand = "展开子任务", collapse = "收起子任务"
    static let invalid = "任务层级无效，无法显示此组。原任务未更改。"
    static func label(_ title: String, count: Int, folded: Bool) -> String {
        [title, TaskBoardGroupHeader.Scope.section.count(count), folded ? expand : collapse]
            .joined(separator: PlanCalendarLayout.separator)
    }
}

private struct PlannerReveal: Equatable {
    let id: UUID
    let ancestors: Set<UUID>
}

/// Across date or priority boundaries a caption carries context without
/// becoming a second drag source, editable row or keyboard target.
struct PlannerParentCaption: View {
    let title: String

    var body: some View {
        let label = PlanOutlineUI.parent + PlanCalendarLayout.separator + title
        Label {
            Text(verbatim: title).lineLimit(PlanCalendarLayout.secondaryLines)
        } icon: {
            Image(systemName: PlanOutlineUI.childSymbol)
        }
        .font(.caption).foregroundStyle(Ink.secondary)
        .accessibilityLabel(Text(verbatim: label)).help(label)
    }
}

/// Rows are display-only. Buttons, selection, dragging and inline editing are
/// supplied by the caller for original items only. Fold state belongs to a
/// single section, even when an ancestor appears in several sections.
struct PlannerTaskRows<Element, Content: View>: View {
    private let elements: [Element]
    private let item: KeyPath<Element, PlanItem>
    private let content: (Element) -> Content
    private let outline: TaskBoardOutline?
    private let positions: [UUID: Int]
    private let reveal: UUID?
    private let locked: Bool
    private let failed: Bool
    @UIState private var folded = Set<UUID>()
    @UIState private var lastReveal: PlannerReveal?

    init(_ rows: [Element], hierarchy: PlannerListHierarchy, item: KeyPath<Element, PlanItem>,
         reveal: UUID? = nil, locked: Bool = false, @ViewBuilder content: @escaping (Element) -> Content) {
        self.elements = rows
        self.item = item
        self.content = content
        self.reveal = reveal
        self.locked = locked
        if hierarchy.isEmpty || rows.isEmpty {
            outline = nil
            positions = [:]
            failed = false
            return
        }
        do {
            let tasks = rows.map { $0[keyPath: item] }
            let result = try hierarchy.outline(for: tasks)
            outline = result
            // Duplicate IDs have already been rejected by the projection.
            positions = Dictionary(tasks.indices.map { (tasks[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            failed = false
        } catch {
            PlanArchivePolicy.log.error("Planner list projection rejected, rows=\(rows.count, privacy: .public)")
            outline = nil
            positions = [:]
            failed = true
        }
    }

    var body: some View {
        if failed {
            Text(PlannerDisclosure.invalid).foregroundStyle(.secondary)
        } else if let outline {
            // ScrollViewReader may resolve its target before onChange. Open
            // only the new path in this frame, allowing a later manual fold.
            let target = reveal.flatMap { id in
                positions[id].map { _ in PlannerReveal(id: id, ancestors: outline.ancestors(of: id)) }
            }
            let hidden = target != lastReveal ? folded.subtracting(target?.ancestors ?? []) : folded
            let visible = outline.visible(collapsed: locked ? [] : hidden)
            ForEach(visible, id: \.plannerKey) { entry in
                let collapsed = !locked && hidden.contains(entry.id)
                Group {
                    if let title = entry.title {
                        TaskBoardGroupHeader(title: title, depth: entry.depth, count: entry.count,
                                             collapsed: collapsed, scope: .section) { toggle(entry.id) }
                            .disabled(locked)
                    } else if let position = positions[entry.id] {
                        actual(elements[position], entry: entry, collapsed: collapsed)
                            .id(entry.id)
                    }
                }
                .modifier(TaskBoardIndent(depth: entry.depth, inset: MistLayout.interval))
            }
            .onChange(of: target, initial: true) { _, next in
                if let next { folded.subtract(next.ancestors) }
                lastReveal = next
            }
        } else {
            ForEach(elements, id: item.appending(path: \.id)) { element in
                content(element)
            }
        }
    }

    private func toggle(_ id: UUID) {
        guard !locked else { return }
        if folded.remove(id) == nil { folded.insert(id) }
    }

    @ViewBuilder private func actual(_ element: Element, entry: TaskBoardOutline.Row, collapsed: Bool) -> some View {
        if entry.count > .zero {
            let label = PlannerDisclosure.label(element[keyPath: item].title, count: entry.count, folded: collapsed)
            HStack(alignment: .firstTextBaseline, spacing: MistLayout.gap) {
                Button { toggle(entry.id) } label: {
                    Image(systemName: collapsed ? PlannerDisclosure.closed : PlannerDisclosure.open)
                        .font(.caption.bold()).foregroundStyle(Ink.accent)
                        .frame(width: MistLayout.interval).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(locked).accessibilityLabel(label).help(label)
                VStack(alignment: .leading, spacing: .zero) { content(element) }
            }
        } else if entry.depth > .zero {
            content(element).padding(.leading, MistLayout.interval + MistLayout.gap)
        } else {
            content(element)
        }
    }
}
