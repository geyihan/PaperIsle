import SwiftUI
import IsleCore

struct DeliverySelection: View {
    private typealias UI = DeliveryUI
    let page: ProjectDelivery
    @Binding var draft: DeliveryDraft
    @UIState private var term = ""

    var body: some View {
        let selection = selection(for: draft.audience)
        let records = term.isEmpty ? page.records : page.records.filter { matches($0.title) }
        let materials = term.isEmpty ? page.materials : page.materials.filter { matches($0.title ?? UI.missing) }
        VStack(alignment: .leading, spacing: UI.gap) {
            Picker(UI.mode, selection: $draft.audience) {
                ForEach(DeliveryDraft.Audience.allCases, id: \.self) { Text($0.rawValue) }
            }.pickerStyle(.segmented)
            Text(draft.audience == .team ? UI.teamHint : UI.hint).font(.caption)
            Toggle(UI.project, isOn: selection.showProject)
            Text(UI.summary).font(.headline)
            TextEditor(text: selection.summary).frame(height: UI.height)
                .accessibilityLabel(UI.summary).id(draft.audience)
            HStack {
                TextField(UI.field, text: Binding(get: { term }, set: { next in
                    if next.count <= PlannerLayout.filterLimit { term = next }
                }))
                Button(UI.clear) {
                    var next = selection.wrappedValue
                    next.records.removeAll()
                    next.materials.removeAll()
                    selection.wrappedValue = next
                }
            }
            List {
                Section(UI.results) {
                    ForEach(records) { item in
                        Toggle(isOn: includes(item.id, in: selection.records)) {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.title)
                                Text(verbatim: detail(item)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section(UI.sources) {
                    ForEach(materials) { item in
                        Toggle(isOn: includes(item.id, in: selection.materials)) {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.title ?? UI.missing)
                                Text(verbatim: source(item)).font(.caption).foregroundStyle(.secondary)
                            }
                        }.disabled(item.title == nil)
                    }
                }
            }
        }.toggleStyle(.checkbox)
    }

    private func source(_ item: ProjectDelivery.Material) -> String {
        [item.library, item.project ? UI.link : nil, item.firstTask, UI.taskCount(item.linkedTasks)]
            .compactMap { $0 }.joined(separator: PlanReport.Format.separator)
    }

    private func matches(_ title: String) -> Bool {
        term.isEmpty || title.localizedCaseInsensitiveContains(term)
    }

    private func selection(for audience: DeliveryDraft.Audience) -> Binding<DeliveryDraft.Selection> {
        let draft = $draft
        return Binding(
            get: { audience == .external ? draft.wrappedValue.external : draft.wrappedValue.team },
            set: { next in
                guard draft.wrappedValue.audience == audience else { return }
                draft.wrappedValue.selection = next
            }
        )
    }

    private func includes<Key: Hashable & Sendable>(_ id: Key, in items: Binding<Set<Key>>) -> Binding<Bool> {
        Binding(get: { items.wrappedValue.contains(id) }, set: { enabled in
            var next = items.wrappedValue
            if enabled { next.insert(id) }
            else { next.remove(id) }
            items.wrappedValue = next
        })
    }

    private func detail(_ row: ProjectDelivery.Record) -> String {
        var fields = [row.origin.label]
        if row.milestone { fields.append(UI.milestone) }
        if let day = row.planned { fields.append(UI.planned + PlanReport.Format.date(day)) }
        if let done = row.completed { fields.append(UI.finished + PlanReport.Format.date(done)) }
        else if row.done { fields.append(UI.unknown) }
        else { fields.append(row.overdue ? UI.overdue : UI.pending) }
        if let seconds = row.actualSeconds { fields.append(UI.actual + UI.actualDuration(seconds)) }
        if let minutes = row.estimate { fields.append(UI.estimate + String(minutes) + UI.minutes) }
        return fields.joined(separator: PlanReport.Format.separator)
    }
}
