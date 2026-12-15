import SwiftUI
import IsleCore

private enum HighlightsUI {
    static let title = "成果精选", choose = "选择成果…", apply = "应用"
    static let scope = "只调整本周完成明细，统计、逾期和下周计划保持不变。"
    static let summaryOnly = "不列完成明细，保留统计"
    static let search = "搜索任务、客户或项目路径", clear = "清除搜索", clearIcon = "xmark.circle.fill"
    static let query = "成果搜索词", empty = "没有匹配的成果"
    static let addAll = "全部选中", removeAll = "全部取消", add = "选中匹配项", remove = "取消匹配项"
    static let size = CGSize(width: 640, height: 464)
    static let singleLine = 1
    static func count(_ count: Int, _ total: Int) -> String { "列出 \(count) / \(total) 项" }
    static func found(_ count: Int) -> String { "匹配 \(count) 项" }
}

/// The search limits batch operations, never the underlying report. A
/// selection uses task identities so duplicate names and repeats stay separate.
struct WorkWeekHighlightResults: Sendable {
    let query: String
    let rows: [PlanItem]
    private let all: Set<UUID>

    init(week: WorkWeek, query: String) throws {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, HighlightsUI.query, limit: PlannerLayout.filterLimit)
        let term = query.clean
        self.query = query
        all = week.completedIDs
        guard !term.isEmpty else { rows = week.completed; return }
        var projects = [String?: Bool]()
        rows = try week.completed.filter { item in
            try Task.checkCancellation()
            let key = item.project?.id
            if let matches = projects[key] {
                return matches || item.title.localizedCaseInsensitiveContains(term)
            }
            let matches = week.highlightPath(for: item).localizedCaseInsensitiveContains(term)
                || week.customer(for: item)?.name.localizedCaseInsensitiveContains(term) == true
            projects[key] = matches
            return matches || item.title.localizedCaseInsensitiveContains(term)
        }
    }

    func selecting(_ include: Bool, in selection: Set<UUID>?) -> Set<UUID> {
        var selected = selection ?? all
        if include { selected.formUnion(rows.lazy.map(\.id)) }
        else { selected.subtract(rows.lazy.map(\.id)) }
        return selected
    }

    func initial(_ selection: Set<UUID>?) throws -> Set<UUID> {
        guard let selection else { return all }
        guard selection.isSubset(of: all) else { throw PlanReport.Format.stale }
        return selection
    }
}

struct WorkWeekHighlightsControl: View {
    private typealias UI = HighlightsUI
    let week: WorkWeek
    @Binding var draft: WorkWeekDraft
    @UIState private var choosing = false

    var body: some View {
        let total = week.completed.count
        let count = draft.highlights?.count ?? total
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(UI.title).font(.headline)
                Spacer()
                Button(UI.choose) { choosing = true }.controlSize(.small).disabled(total == .zero)
            }
            Text(count == .zero && total > .zero ? UI.summaryOnly : UI.count(count, total))
                .font(.callout).foregroundStyle(Ink.secondary).monospacedDigit()
        }
        .help(UI.scope)
        .sheet(isPresented: $choosing) {
            WorkWeekHighlightsSheet(week: week, original: draft.highlights) { ids in
                guard draft.start == week.start, draft.reportFolders == week.reportFolders else { return }
                draft.highlights = ids
            }
        }
    }
}

private struct WorkWeekHighlightsSheet: View {
    private typealias UI = HighlightsUI
    let week: WorkWeek
    let original: Set<UUID>?
    let apply: (Set<UUID>?) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var query = ""
    @UIState private var results: WorkWeekHighlightResults?
    @UIState private var selected: Set<UUID> = []
    @UIState private var issue: String?

    private var current: WorkWeekHighlightResults? {
        results?.query == query && issue == nil ? results : nil
    }

    var body: some View {
        let total = week.completed.count
        let searching = current?.query.clean.isEmpty == false
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.title).font(.title2.weight(.semibold))
                Spacer()
                Text(UI.count(results == nil ? original?.count ?? total : selected.count, total))
                    .monospacedDigit().foregroundStyle(Ink.accent)
            }
            Text(UI.scope).font(.callout).foregroundStyle(Ink.secondary)
            HStack {
                TextField(UI.search, text: $query)
                if !query.isEmpty {
                    IconButton(UI.clearIcon, UI.clear) { query = "" }
                }
                Group {
                    Button(searching ? UI.add : UI.addAll) {
                        if let current { selected = current.selecting(true, in: selected) }
                    }
                    Button(searching ? UI.remove : UI.removeAll) {
                        if let current { selected = current.selecting(false, in: selected) }
                    }
                }.disabled(current?.rows.isEmpty != false)
            }
            rows.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Ink.chrome).border(Ink.edge)
            HStack {
                if let current, searching {
                    Text(UI.found(current.rows.count)).foregroundStyle(Ink.secondary)
                } else if selected.isEmpty, current != nil {
                    Text(UI.summaryOnly).foregroundStyle(Ink.secondary)
                }
                Spacer()
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(UI.apply) {
                    guard current != nil else { return }
                    apply(selected.count == total ? nil : selected)
                    dismiss()
                }.disabled(current == nil).themedPrimary()
            }
        }
        .padding(WorkWeekUI.padding).frame(width: UI.size.width, height: UI.size.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .task(id: query) { await search(query) }
    }

    @ViewBuilder private var rows: some View {
        if let issue {
            Text(issue).foregroundStyle(.red)
        } else if let current {
            if current.rows.isEmpty {
                Text(UI.empty).foregroundStyle(Ink.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: .zero) {
                        ForEach(current.rows) { item in
                            row(item, query: current.query)
                            Divider()
                        }
                    }
                }.id(current.query)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func row(_ item: PlanItem, query: String) -> some View {
        let project = week.highlightPath(for: item)
        let completion = item.completed.map { PlanReport.Format.date($0, time: true) }
        let detail = [completion, item.origin.label, project].compactMap { $0 }
            .joined(separator: PlanReport.Format.separator)
        return Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: { include in
            guard current?.query == query else { return }
            if include { selected.insert(item.id) } else { selected.remove(item.id) }
        })) {
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text(verbatim: item.title).lineLimit(UI.singleLine)
                Text(verbatim: detail).font(.callout).foregroundStyle(Ink.secondary)
                    .lineLimit(UI.singleLine).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .toggleStyle(.checkbox).padding(.horizontal, MistLayout.interval).padding(.vertical, MistLayout.gap)
        .help(item.title + PlanReport.Format.newline + detail)
    }

    private func search(_ value: String) async {
        issue = nil
        let task = Task.detached(priority: .userInitiated) { [week] in
            try WorkWeekHighlightResults(week: week, query: value)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                               onCancel: { task.cancel() })
            guard !Task.isCancelled, query == value else { return }
            if results == nil { selected = try result.initial(original) }
            results = result
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, query == value else { return }
            issue = error.localizedDescription
        }
    }
}
