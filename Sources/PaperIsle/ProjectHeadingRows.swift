import SwiftUI

/// Only the visible project rows participate. The real parent tree is
/// projected separately inside each section, including read-only captions
/// for parents in another section. A heading is never a task or scroll ID.
struct ProjectHeadingRows<Element, Content: View>: View {
    private struct Section: Identifiable {
        let id: UUID?
        let title: String
        let rows: [Element]
    }

    private enum UI {
        static var open: String { "chevron.down" }
        static var closed: String { "chevron.right" }
    }

    private let sections: [Section]
    private let hierarchy: PlannerListHierarchy
    private let item: KeyPath<Element, PlanItem>
    private let reveal: UUID?
    private let locked: Bool
    private let content: (Element) -> Content
    @UIState private var folded = Set<UUID?>()

    init(_ rows: [Element], project: String, headings: ProjectHeadings,
         hierarchy: PlannerListHierarchy, item: KeyPath<Element, PlanItem>,
         reveal: UUID? = nil, locked: Bool = false, @ViewBuilder content: @escaping (Element) -> Content) {
        self.item = item
        self.hierarchy = hierarchy
        self.reveal = reveal
        self.locked = locked
        self.content = content
        sections = headings.groups(rows, in: project, item: item).map {
            Section(id: $0.heading?.id, title: $0.heading?.title ?? ProjectHeadingUI.none, rows: $0.rows)
        }
    }

    var body: some View {
        ForEach(sections) { section in
            let targeted = reveal.map { id in section.rows.contains { $0[keyPath: item].id == id } } ?? false
            let closed = folded.contains(section.id) && !targeted && !locked
            Button {
                if closed { folded.remove(section.id) } else { folded.insert(section.id) }
            } label: {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: closed ? UI.closed : UI.open).font(.caption.bold())
                    Text(verbatim: section.title).font(.headline).lineLimit(ProjectHeadingUI.lineLimit)
                    Text(section.rows.count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                    Spacer()
                }
                .foregroundStyle(Ink.accent)
                .padding(.vertical, MistLayout.interval)
                .padding(.horizontal, MistLayout.gap)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(locked || targeted).help(section.title)
            .accessibilityAddTraits(.isHeader)
            .onChange(of: targeted, initial: true) { _, active in
                if active { folded.remove(section.id) }
            }
            if !closed {
                PlannerTaskRows(section.rows, hierarchy: hierarchy, item: item, reveal: reveal,
                                locked: locked, content: content)
            }
        }
    }
}
