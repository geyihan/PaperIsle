import SwiftUI

private enum Config {
    static let sidebarWidth: CGFloat = 290, sheetWidth: CGFloat = 460, sheetHeight: CGFloat = 420
    static let editorHeight: CGFloat = 110, padding: CGFloat = 12, spacing: CGFloat = 10, corner: CGFloat = 6, tiny: CGFloat = 2
    static let maxSearchLength = 80
}

private enum Copy {
    static let completed = "实际完成", leaf = "末级交付", selected = "已选成果", choose = "成果精选"
    static let summary = "摘要", includeNext = "包含下期计划", search = "搜索任务或项目"
    static let selectMatched = "全选匹配", clear = "清空", cancel = "取消", apply = "应用"
}

struct PeriodControls: View {
    let facts: ReportFacts
    @Binding var draft: PeriodDraft
    var insights: WeekInsights?
    var pickerPaths = [String: String]()
    @UIState private var showingPicker = false
    @UIState private var initialHighlights: Set<UUID> = []
    @UIState private var summaryError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Config.spacing) {
                HStack {
                    LabeledContent(Copy.completed, value: "\(facts.completed.count)")
                    Spacer()
                    if let insights {
                        LabeledContent(ReviewUI.held, value: "\(insights.remaining.count)")
                    } else { LabeledContent(Copy.leaf, value: "\(facts.leaf)") }
                }
                HStack {
                    LabeledContent(Copy.selected, value: "\(draft.highlights?.count ?? facts.completed.count)")
                    Spacer()
                    Button(Copy.choose, action: openPicker)
                }
                Text(Copy.summary).font(.headline)
                TextEditor(text: Binding(get: { draft.summary }, set: { updateSummary($0) }))
                    .frame(minHeight: Config.editorHeight)
                    .overlay(RoundedRectangle(cornerRadius: Config.corner).stroke(.quaternary))
                if let summaryError {
                    Text(summaryError).font(.caption).foregroundStyle(.red)
                }
                if let insights {
                    Toggle(ReviewUI.reasons, isOn: $draft.includeMoves).disabled(insights.moves.isEmpty)
                    Toggle(ReviewUI.notes, isOn: $draft.includeNotes).disabled(insights.notes == nil)
                }
                Toggle(insights == nil ? WorkWeekUI.overdue : ReviewUI.pending, isOn: Binding(get: { draft.includeOverdue ?? false },
                                                       set: { draft.includeOverdue = $0 }))
                Toggle(Copy.includeNext, isOn: $draft.includeNext)
            }
            .padding(Config.padding)
        }
        .frame(width: Config.sidebarWidth)
        .sheet(isPresented: $showingPicker) {
            HighlightPickerSheet(items: facts.completed, paths: pickerPaths, initial: initialHighlights) { selected in
                draft.highlights = selected
                showingPicker = false
            } onCancel: {
                showingPicker = false
            }
        }
    }

    private func openPicker() {
        initialHighlights = draft.highlights ?? Set(facts.completed.map(\.reviewIdentity))
        showingPicker = true
    }

    private func updateSummary(_ value: String) {
        do {
            try PlanPolicy.check(value, Copy.summary, limit: PlanPolicy.maxNote, lines: true, empty: true)
            draft.summary = value
            summaryError = nil
        } catch {
            summaryError = error.localizedDescription
        }
    }
}

private struct HighlightPickerSheet: View {
    let items: [PlanItem]
    let paths: [String: String]
    private func detail(_ item: PlanItem) -> String {
        let name = item.project.map { paths[$0.id] ?? $0.name }
        return [item.origin.label, name].compactMap { $0 }.joined(separator: PlanReport.Format.separator)
    }
    let initial: Set<UUID>
    let onApply: (Set<UUID>) -> Void
    let onCancel: () -> Void
    @UIState private var selected: Set<UUID> = []
    @UIState private var query = ""

    private var filtered: [PlanItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(needle)
                || detail($0).localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        let matched = filtered
        VStack(spacing: Config.spacing) {
            Text(Copy.choose).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
            TextField(Copy.search, text: Binding(get: { query }, set: { if $0.count <= Config.maxSearchLength { query = $0 } }))
                .textFieldStyle(.roundedBorder)
            List(matched, id: \.reviewIdentity) { item in
                Toggle(isOn: selectionBinding(for: item.reviewIdentity)) {
                    HStack {
                        VStack(alignment: .leading, spacing: Config.tiny) {
                            Text(item.title).lineLimit(1)
                            Text(verbatim: detail(item)).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(detail(item))
                        }
                        Spacer()
                        if let completed = item.completed {
                            Text(completed.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
            HStack {
                Button(Copy.selectMatched) { selected.formUnion(matched.map(\.reviewIdentity)) }.disabled(matched.isEmpty)
                Button(Copy.clear) { selected.removeAll() }.disabled(selected.isEmpty)
                Spacer()
                Button(Copy.cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button(Copy.apply) { onApply(selected) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Config.padding)
        .frame(width: Config.sheetWidth, height: Config.sheetHeight)
        .onAppear { selected = initial }
    }

    private func selectionBinding(for id: UUID) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { if $0 { selected.insert(id) } else { selected.remove(id) } })
    }
}
