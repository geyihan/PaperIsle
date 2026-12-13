import SwiftUI
import IsleCore
import OSLog

private enum ExistingTaskUI {
    static let search = "搜索任务名称、项目路径或标签", query = "任务搜索词"
    static let attach = "关联", keep = "保留原文定位", more = "显示更多", pending = "待核对"
    static let firstRead = "尚未同步任务", syncHint = "先在计划中心读取 OmniFocus，再回来关联任务。"
    static let empty = "没有可关联的任务", emptyHint = "仅列出可用且尚未关联文档的任务。可在计划中心重新同步。"
    static let retry = "试试其他任务名称、项目路径或标签。"
    static let failed = "无法列出任务", limit = "关联数量已达上限"
    static let link = "link", line = 1, pageSize = QuickOpenPolicy.rowLimit
    static let log = Logger(subsystem: Policy.subsystem, category: "existing-task-picker")
}

/// The same task can appear in both archives. Only the remote ID establishes
/// identity. Display names are never used to authorize a link.
struct ExistingTaskIndex: Sendable {
    struct Row: Identifiable, Sendable {
        var id: UUID { item.id }
        let item: PlanItem
        let project: String
        var disambiguator: String?
    }

    private struct Label: Hashable {
        let title: String
        let project: String
    }

    let rows: [Row]

    init(items: [PlanItem], catalog: OmniCatalog?, linked: Set<String>) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems, linked.count <= TaskLinkArchivePolicy.maxItems,
              linked.allSatisfy(TaskLinkPolicy.validID) else { throw PlanArchivePolicy.invalidSync }
        try catalog?.validate(items: items)
        let access = OmniCompletionAccess(enabled: true, catalog: catalog)
        var ids = Set<UUID>(), remote = Set<String>()
        var first = [Label: Int](), available = [Row]()
        for item in items {
            try Task.checkCancellation()
            guard item.key == nil, let id = item.remoteID, !linked.contains(id),
                  !access.isHistorical(id), ExistingTaskLink.canAttach(item) else { continue }
            guard ids.insert(item.id).inserted, remote.insert(id).inserted else { throw PlanArchivePolicy.invalidSync }
            try item.validate()
            let project = item.project?.fullName ?? OmniSyncUI.inbox
            let label = Label(title: item.title, project: project)
            var row = Row(item: item, project: project)
            if let earlier = first[label] {
                available[earlier].disambiguator = available[earlier].item.remoteID
                row.disambiguator = id
            } else { first[label] = available.count }
            available.append(row)
        }
        rows = available
    }

    func matches(_ query: String) throws -> [Row] {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, ExistingTaskUI.query, limit: PlannerLayout.filterLimit)
        let term = query.clean
        guard !term.isEmpty else { return rows }
        return try rows.filter { row in
            try Task.checkCancellation()
            return row.item.title.localizedCaseInsensitiveContains(term)
                || row.project.localizedCaseInsensitiveContains(term)
                || row.item.tags.contains { $0.fullName.localizedCaseInsensitiveContains(term) }
        }
    }
}

struct ExistingTaskPicker: View {
    private typealias UI = ExistingTaskUI
    private typealias Layout = TaskPanelLayout
    @ObservedObject var plans: PlanStore
    @ObservedObject var store: TaskLinkStore
    let key: EntryKey
    let anchor: Clipping?
    let reload: () -> Void
    let attach: (PlanItem, Clipping?, UUID) -> Void

    private struct Snapshot: Hashable {
        let version: UUID
        let linked: Set<String>
    }

    private struct Request: Hashable {
        let snapshot: Snapshot
        let pendingNames: Set<String>
        let query: String
    }

    @UIState private var keepAnchor = true
    @UIState private var query = ""
    @UIState private var limit = UI.pageSize
    @UIState private var rendered: Request?
    @UIState private var index: ExistingTaskIndex?
    @UIState private var rows = [ExistingTaskIndex.Row]()
    @UIState private var issue: String?
    @FocusState private var focused: Bool

    private var request: Request {
        let pending = store.items.lazy.filter { $0.key == key && $0.remoteID == nil }
        return Request(snapshot: Snapshot(version: plans.generation, linked: Set(store.items.compactMap(\.remoteID))),
                       pendingNames: Set(pending.map { Organization.key($0.title) }), query: query)
    }

    private var capacity: String? {
        if store.items.count >= TaskLinkArchivePolicy.maxItems { return TaskLinkArchivePolicy.full.message }
        if store.items.lazy.filter({ $0.key == key }).count >= TaskLinkPolicy.maxPerDocument {
            return TaskLinkArchivePolicy.documentFull.message
        }
        return nil
    }

    var body: some View {
        let input = request
        VStack(spacing: MistLayout.interval) {
            HStack(spacing: MistLayout.interval) {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: OmniSyncUI.searchIcon).foregroundStyle(Ink.secondary)
                    TextField(UI.search, text: $query).textFieldStyle(.plain).focused($focused).accessibilityLabel(UI.search)
                    if !query.isEmpty { IconButton(OmniSyncUI.clearIcon, OmniSyncUI.clear) { query = ""; focused = true } }
                }
                .padding(.leading, MistLayout.interval).frame(height: PlannerLayout.stripHeight)
                .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                if rendered == input, issue == nil, plans.issue == nil, capacity == nil {
                    Text(OmniSyncUI.found(rows.count)).font(.callout.monospacedDigit()).foregroundStyle(Ink.secondary)
                }
                Button(action: reload) { Label(Layout.reload, systemImage: Layout.reloadIcon) }.help(Layout.reloadHelp)
            }
            if let anchor {
                HStack(spacing: MistLayout.interval) {
                    Toggle(UI.keep, isOn: $keepAnchor).toggleStyle(.checkbox).fixedSize()
                    Text(verbatim: anchor.quote).lineLimit(UI.line).truncationMode(.middle)
                        .foregroundStyle(Ink.secondary).help(anchor.quote)
                    Spacer(minLength: .zero)
                }.font(.callout)
            }
            Divider()
            Group {
                if let failure = plans.issue {
                    BlankState(symbol: OmniSyncUI.warning, title: UI.failed, detail: failure)
                } else if let capacity {
                    BlankState(symbol: UI.link, title: UI.limit, detail: capacity)
                } else if plans.lastSync == nil {
                    BlankState(symbol: OmniSyncUI.doneIcon, title: UI.firstRead, detail: UI.syncHint)
                } else {
                    results(input).task(id: input) { await search(input) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, Layout.margin).padding(.top, Layout.sectionGap)
        .onAppear { focused = true }
    }

    @ViewBuilder private func results(_ input: Request) -> some View {
        if rendered != input {
            ProgressView().controlSize(.small)
        } else if let issue {
            BlankState(symbol: OmniSyncUI.warning, title: UI.failed, detail: issue)
        } else if index?.rows.isEmpty == true {
            BlankState(symbol: UI.link, title: UI.empty, detail: UI.emptyHint)
        } else if rows.isEmpty {
            BlankState(symbol: OmniSyncUI.searchIcon, title: OmniSyncUI.noMatch, detail: UI.retry)
        } else {
            ScrollView {
                LazyVStack(spacing: .zero) {
                    ForEach(rows.prefix(limit)) { row in
                        line(row, input: input)
                        Divider()
                    }
                    if rows.count > limit { Button(UI.more) { limit += UI.pageSize }.padding(.vertical, MistLayout.interval) }
                }
            }.id(input)
        }
    }

    private func line(_ row: ExistingTaskIndex.Row, input: Request) -> some View {
        let tags = row.item.tags.map(\.fullName).joined(separator: OmniSyncUI.tagsSeparator)
        let context = tags.isEmpty ? row.project : row.project + OmniSyncUI.separator + tags
        let pending = !input.pendingNames.isEmpty &&
            input.pendingNames.contains(Organization.key(ExistingTaskLink.fallbackTitle(row.item.title)))
        return HStack(spacing: MistLayout.interval) {
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                HStack(spacing: MistLayout.gap) {
                    Text(verbatim: row.item.title).fontWeight(.medium).lineLimit(UI.line)
                    if let id = row.disambiguator {
                        Text(verbatim: id).font(.caption.monospaced()).lineLimit(UI.line).truncationMode(.middle)
                            .foregroundStyle(Ink.secondary).help(id)
                    }
                }
                Text(verbatim: context).font(.callout).foregroundStyle(Ink.secondary)
                    .lineLimit(UI.line).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(row.item.title + OmniSyncUI.separator + context)
            Text(row.item.status.label).font(.callout).foregroundStyle(Ink.secondary).fixedSize()
            if pending {
                Text(UI.pending).foregroundStyle(Ink.secondary).fixedSize().help(TaskLinkArchivePolicy.pending.message)
            } else {
                Button(UI.attach) {
                    guard input == request, plans.issue == nil, store.issue == nil, capacity == nil else { return }
                    attach(row.item, keepAnchor ? anchor : nil, input.snapshot.version)
                }.fixedSize().accessibilityHint(row.item.title + OmniSyncUI.separator + row.project)
            }
        }.padding(.vertical, MistLayout.interval)
    }

    private func search(_ input: Request) async {
        let items = plans.items, catalog = plans.catalog
        let cached = rendered?.snapshot == input.snapshot ? index : nil
        let worker = Task.detached(priority: .userInitiated) {
            if !input.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            let index = try cached ?? ExistingTaskIndex(items: items, catalog: catalog, linked: input.snapshot.linked)
            return try (index, index.matches(input.query))
        }
        do {
            let (updated, matches) = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                          onCancel: { worker.cancel() })
            guard !Task.isCancelled, input == request else { return }
            index = updated
            rows = matches
            issue = nil
            UI.log.debug("Prepared task candidates, count \(matches.count, privacy: .public)")
        } catch is CancellationError { return } catch {
            guard !Task.isCancelled, input == request else { return }
            issue = error.localizedDescription
            rows = []
            index = nil
            UI.log.error("Rejected task candidates or search input")
        }
        limit = UI.pageSize
        rendered = input
    }
}
