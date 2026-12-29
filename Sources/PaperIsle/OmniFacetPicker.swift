import SwiftUI
import IsleCore

private enum OmniFacetUI {
    static let width: CGFloat = 354, height: CGFloat = 306, row: CGFloat = 32
    static let inbox = "收件箱", noTags = "选择标签", stale = "选项已失效，请清除后重新选择"
    static let search = "搜索名称或上级路径", clear = "清除选择", clearSearch = "清除搜索"
    static let done = "完成", noMatch = "没有匹配项", noOptions = "目录中没有可选项"
    static let queryLabel = "目录搜索词", single = "选择一个项目，留空放入收件箱"
    static let required = "选择项目（必选）", requiredHint = "仅显示当前范围内的项目"
    static let project = "list.bullet", tag = "tag", filter = "magnifyingglass", close = "xmark.circle.fill"
    static let indicator = "chevron.up.chevron.down", selected = "checkmark"
    static let separator = "、", samePath = " · "
    static func count(_ count: Int, limit: Int) -> String { "已选 \(count) / \(limit)" }
}

/// Source IDs, never a displayed name or a delimiter, identify selections.
struct OmniFacetList: Sendable {
    struct Option: Identifiable, Sendable {
        let id: String
        let label: String

        init(_ option: PlanFacet, duplicate: Bool, display: String? = nil) {
            id = option.id
            label = display ?? (duplicate ? option.fullName + OmniFacetUI.samePath + id : option.fullName)
        }
    }
    let entries: [Option]

    static func projectLabel(_ selected: String?, in options: [PlanFacet], required: Bool,
                             labels: [String: String] = [:]) -> String {
        guard let selected else { return required ? OmniFacetUI.required : OmniFacetUI.inbox }
        guard let project = options.first(where: { $0.id == selected }) else { return OmniFacetUI.stale }
        if let label = labels[selected] { return label }
        let duplicate = options.contains { $0.id != project.id && $0.fullName == project.fullName }
        return Option(project, duplicate: duplicate).label
    }

    enum Source: Sendable {
        case directory, todayProjects, todayTags

        var maximum: Int {
            switch self {
            case .directory: PlanPolicy.maxRemote
            case .todayProjects: PlanPolicy.maxRemote + PlanPolicy.maxItems
            case .todayTags: OmniCatalog.maxTags + PlanPolicy.maxItems * PlanPolicy.maxTags
            }
        }
    }

    init(_ options: [PlanFacet], labels: [String: String] = [:], source: Source = .directory) throws {
        guard options.count <= source.maximum else { throw PlanArchivePolicy.invalidSync }
        var ids = Set<String>(), seen = Set<String>(), repeated = Set<String>()
        for option in options {
            try Task.checkCancellation()
            try option.validate()
            guard ids.insert(option.id).inserted else { throw PlanArchivePolicy.invalidSync }
            if !seen.insert(option.fullName).inserted { repeated.insert(option.fullName) }
        }
        entries = options.map { Option($0, duplicate: repeated.contains($0.fullName), display: labels[$0.id]) }
    }

    func matches(_ input: String) throws -> [Option] {
        try PlanPolicy.checkInput(input, OmniFacetUI.queryLabel, limit: PlannerLayout.filterLimit)
        let term = input.clean
        if term.isEmpty { return entries }
        return try entries.filter {
            try Task.checkCancellation()
            return $0.label.localizedCaseInsensitiveContains(term)
        }
    }
}

/// Reused by the planner and the document-to-task sheet. The popover only edits
/// draft identifiers. Dismissing it never sends an automation request.
struct OmniFacetPicker: View {
    private typealias UI = OmniFacetUI
    let options: [PlanFacet]
    @Binding var selected: [String]
    let kind: PlanGroup
    let limit: Int
    var requireProject = false
    var projectLabels: [String: String] = [:]
    @UIState private var presenting = false

    private var label: String {
        if kind == .project {
            guard selected.count <= TaskFacetSelection.projectLimit else { return UI.stale }
            return OmniFacetList.projectLabel(selected.first, in: options, required: requireProject, labels: projectLabels)
        }
        if selected.isEmpty { return UI.noTags }
        let wanted = Set(selected)
        let labels = options.compactMap { wanted.contains($0.id) ? $0.fullName : nil }
        guard labels.count == selected.count else { return UI.stale }
        return labels.joined(separator: UI.separator)
    }

    var body: some View {
        let title = label
        Button { presenting = true } label: {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: kind == .project ? UI.project : UI.tag).foregroundStyle(Ink.secondary)
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(selected.isEmpty ? Ink.secondary : Ink.primary)
                Spacer(minLength: MistLayout.gap)
                Image(systemName: UI.indicator).font(.caption).foregroundStyle(Ink.secondary)
            }
            .padding(.horizontal, MistLayout.interval).frame(minHeight: TaskPanelLayout.rowHeight)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay { RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(Ink.edge) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(kind.label).accessibilityValue(title)
        .disabled(kind == .library || limit <= .zero || limit > PlanPolicy.maxTags)
        .popover(isPresented: $presenting) {
            OmniFacetPopover(options: options, selected: $selected, single: kind == .project,
                             limit: limit, close: { presenting = false }, labels: projectLabels, requireProject: requireProject)
        }
    }
}

struct OmniFacetPopover: View {
    /// Filter pickers also distinguish "all" from unassigned items.
    /// Draft pickers keep their original clear and multi-selection behavior.
    struct FilterOptions {
        let all: String
        let unassigned: String?
        let onlyUnassigned: Bool
        let selectUnassigned: () -> Void
    }
    private typealias UI = OmniFacetUI
    let options: [PlanFacet]
    @Binding var selected: [String]
    let single: Bool
    let limit: Int
    let close: () -> Void
    var filters: FilterOptions? = nil
    var source: OmniFacetList.Source = .directory
    var labels: [String: String] = [:]
    var requireProject = false
    @UIState private var query = ""
    @UIState private var index: OmniFacetList?
    @UIState private var rows: [OmniFacetList.Option]?
    @UIState private var issue: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: UI.filter).foregroundStyle(Ink.secondary)
                TextField(UI.search, text: $query).textFieldStyle(.plain).focused($focused)
                if !query.isEmpty { IconButton(UI.close, UI.clearSearch) { query = "" } }
            }
            .padding(.leading, MistLayout.interval).frame(height: PlannerLayout.stripHeight)
            .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            if let filters {
                HStack {
                    Button(filters.all) { selected = []; close() }
                        .foregroundStyle(selected.isEmpty && !filters.onlyUnassigned ? Ink.accent : Ink.primary)
                    if let unassigned = filters.unassigned {
                        Button(unassigned) { filters.selectUnassigned(); close() }
                            .foregroundStyle(filters.onlyUnassigned ? Ink.accent : Ink.primary)
                    }
                    Spacer()
                }
            }
            Group {
                if let issue {
                    Text(issue).foregroundStyle(.red)
                } else if let rows {
                    if rows.isEmpty {
                        Text(options.isEmpty ? UI.noOptions : UI.noMatch).foregroundStyle(Ink.secondary)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: MistLayout.compact) {
                                ForEach(rows) { option in row(option) }
                            }
                        }
                    }
                } else { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if filters == nil {
                    Text(single ? (requireProject ? UI.requiredHint : UI.single) : UI.count(selected.count, limit: limit))
                        .font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                if filters == nil && !requireProject {
                    Button(UI.clear) { selected = []; if single { close() } }.disabled(selected.isEmpty)
                }
                Button(UI.done, action: close)
            }
        }
        .padding(PlannerLayout.gap).frame(width: UI.width, height: UI.height)
        .background(Ink.paper).foregroundStyle(Ink.primary)
        .onAppear { focused = true }
        .task(id: query) { await search(query) }
    }

    private func row(_ option: OmniFacetList.Option) -> some View {
        let chosen = selected.contains(option.id)
        let blocked = !single && !chosen && selected.count >= limit
        return Button {
            if single { selected = [option.id]; close() }
            else if chosen { selected.removeAll { $0 == option.id } }
            else if selected.count < limit { selected.append(option.id) }
        } label: {
            HStack {
                Text(verbatim: option.label).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: MistLayout.gap)
                if chosen { Image(systemName: UI.selected) }
            }
            .padding(.horizontal, MistLayout.interval)
            .frame(height: UI.row).contentShape(Rectangle())
            .foregroundStyle(chosen ? Ink.accent : (blocked ? Ink.secondary : Ink.primary))
            .background(chosen ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        }
        .buttonStyle(.plain).disabled(blocked).help(option.label)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func search(_ term: String) async {
        rows = nil
        issue = nil
        let previous = index, options = options, labels = labels, source = source
        let worker = Task.detached(priority: .userInitiated) {
            let list = try previous ?? OmniFacetList(options, labels: labels, source: source)
            return try (list, list.matches(term))
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            guard !Task.isCancelled, query == term else { return }
            index = result.0
            rows = result.1
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, query == term else { return }
            issue = error.localizedDescription
        }
    }
}
