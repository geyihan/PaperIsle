import SwiftUI
import OSLog

/// All checkboxes address live folder IDs. The display path includes the
/// directory's stable ordinal for folders with otherwise identical names.
struct WorkWeekCustomerList: View {
    private enum UI {
        static let search = "搜索客户名称或路径", selected = "只看已选", clear = "清空选择"
        static let noResults = "换一个客户名称或上级路径。"
        static let noSelection = "取消「只看已选」可浏览全部可选客户。"
        static let full = "最多可选择 \(PlanPolicy.maxPreferences) 个客户。"
        static let clearHelp = "清空本次勾选，包括不在搜索结果中的客户。"
        static let lines = 1
        static func count(_ value: Int) -> String { "\(value) / \(PlanPolicy.maxPreferences)" }
    }

    private struct Search: Equatable, Sendable {
        let text: String
        let selected: Set<String>?

        func matching(_ directory: OmniFolderIndex) throws -> [PlanFacet] {
            guard PlanChoiceLayout.valid(text) else { throw PlanPolicy.invalid }
            let term = text.clean
            return try directory.folders.filter { folder in
                try Task.checkCancellation()
                guard selected?.contains(folder.id) != false,
                      let name = directory.label(for: folder.id) else { return false }
                return term.isEmpty || name.localizedCaseInsensitiveContains(term)
            }
        }
    }

    let directory: OmniFolderIndex
    @Binding var selected: Set<String>
    @Binding var query: String
    @UIState private var selectedOnly = false
    @UIState private var matches: (search: Search, rows: [PlanFacet])?

    private var request: Search? {
        guard PlanChoiceLayout.valid(query) else { return nil }
        return Search(text: query, selected: selectedOnly ? selected : nil)
    }
    private var full: Bool { selected.count >= PlanPolicy.maxPreferences }

    var body: some View {
        let search = request
        VStack(spacing: .zero) {
            VStack(spacing: MistLayout.interval) {
                PlanChoiceSearch(text: $query, prompt: UI.search)
                HStack(spacing: MistLayout.interval) {
                    Toggle(UI.selected, isOn: $selectedOnly).toggleStyle(.checkbox)
                    Spacer(minLength: .zero)
                    Text(UI.count(selected.count)).monospacedDigit()
                        .foregroundStyle(full ? Ink.accent : Ink.secondary).help(UI.full)
                    Button(UI.clear) {
                        selected = []
                        selectedOnly = false
                    }.disabled(selected.isEmpty).help(UI.clearHelp)
                }.font(.callout)
            }.padding(PlannerLayout.gap)
            Divider()
            choices(search)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Ink.sidebar)
        .task(id: search) { if let search { await find(search) } }
    }

    @ViewBuilder private func choices(_ search: Search?) -> some View {
        if search == nil {
            PlanChoiceList(valid: false, empty: true, hint: PlanChoiceLayout.invalidSearch) { EmptyView() }
        } else if let matches, matches.search == search {
            let hint = directory.folders.isEmpty ? CustomerUI.scopedEmpty : selectedOnly ? UI.noSelection : UI.noResults
            PlanChoiceList(valid: true, empty: matches.rows.isEmpty, hint: hint) {
                ForEach(matches.rows) { folder in row(folder, for: matches.search) }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func row(_ folder: PlanFacet, for search: Search) -> some View {
        let name = directory.label(for: folder.id) ?? folder.fullName
        let checked = selected.contains(folder.id)
        let locked = !checked && full
        return Toggle(isOn: Binding(get: { selected.contains(folder.id) }, set: { value in
            guard request == search, directory.label(for: folder.id) != nil else { return }
            if value {
                guard !full else { return }
                selected.insert(folder.id)
            } else {
                selected.remove(folder.id)
            }
        })) {
            Text(verbatim: name).lineLimit(UI.lines).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox).disabled(locked)
        .padding(.horizontal, MistLayout.interval).frame(height: PlanChoiceLayout.rowHeight)
        .background(checked ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .help(locked ? UI.full : name)
    }

    private func find(_ search: Search) async {
        let job = Task.detached(priority: .userInitiated) { [directory] in try search.matching(directory) }
        do {
            let rows = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, search == request else { return }
            matches = (search, rows)
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, search == request else { return }
            matches = (search, [])
            PlanArchivePolicy.log.warning("Weekly report customer search rejected")
        }
    }
}
