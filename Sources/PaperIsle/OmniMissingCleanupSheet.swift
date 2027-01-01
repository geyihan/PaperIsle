import SwiftUI
import IsleCore
import OSLog

enum OmniCleanupUI {
    struct Request: Identifiable {
        let id: UUID
        let query: String
    }

    static let width: CGFloat = 700, height: CGFloat = 464
    static let entry = "清理副本…", undo = "撤销", title = "清理失联副本"
    static let entryHelp = "检查并选择要从纸屿本机移除的失联副本"
    static let scope = "只清理纸屿本机副本，不会修改 OmniFocus 原任务或已保存的周复盘。"
    static let limit = "仅能在本次同步详情中撤销最近一次清理。关闭详情或计划更新后无法撤销。"
    static let search = "搜索任务或项目", selectAll = "全选可清理项", clearAll = "取消全选"
    static let preview = "预览清理…", back = "返回选择", lock = "lock.fill"
    static let failed = "无法清理副本", locked = "匹配的副本均受保护"
    static let busy = "同步或写入尚未结束，暂时无法清理。"
    static let expired = "计划或文档关联已变化，请关闭后重新选择。"
    static func confirm(_ count: Int) -> String { "确认清理 \(count) 项失联副本" }
    static func remove(_ count: Int) -> String { "清理 \(count) 项" }
    static func cleaned(_ count: Int) -> String { "已清理 \(count) 项本机副本" }
    static func identifier(_ id: String) -> String { "OmniFocus ID  \(id)" }
    static func totals(_ selected: Int, _ available: Int, _ protected: Int) -> String {
        "已选 \(selected) 项  ·  可清理 \(available) 项  ·  受保护 \(protected) 项"
    }

    @MainActor static func available(_ model: Workspace) -> Bool {
        model.omniEnabled && !model.inProgress && !model.omniWrites.busy && !model.taskTransfer.busy &&
            model.omniRefresh.reading == nil && !model.omniRefresh.requiresRefresh &&
            model.plans.issue == nil && model.plans.lastSync != nil
    }
}

extension OmniMissingCleanup {
    struct Page: Sendable {
        let query: String
        let rows: [Row]
        let eligible: Set<UUID>

        init(_ review: Review, query: String) throws {
            try Task.checkCancellation()
            try PlanPolicy.checkInput(query, OmniCleanupUI.search, limit: PlannerLayout.filterLimit)
            let term = query.clean
            var visible = [Row](), candidates = Set<UUID>()
            for row in review.rows {
                try Task.checkCancellation()
                guard term.isEmpty || row.item.title.localizedCaseInsensitiveContains(term)
                        || row.item.project?.fullName.localizedCaseInsensitiveContains(term) == true else { continue }
                visible.append(row)
                if row.protection == nil { candidates.insert(row.id) }
            }
            self.query = query
            rows = visible
            eligible = candidates
        }
    }
}

struct OmniMissingCleanupSheet: View {
    private typealias UI = OmniCleanupUI
    private typealias Layout = OmniSyncUI
    private typealias Cleanup = OmniMissingCleanup
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    @ObservedObject private var transfer: TaskTransfer
    private let request: OmniCleanupUI.Request
    private let onComplete: (PlanStore.MissingUndo) -> Void
    @UIState private var query: String
    @UIState private var review: Cleanup.Review?
    @UIState private var page: Cleanup.Page?
    @UIState private var selection = Set<UUID>()
    @UIState private var preview: Cleanup.Preview?
    @UIState private var issue: String?
    @UIState private var invalidated = false

    init(model: Workspace, request: OmniCleanupUI.Request,
         onComplete: @escaping (PlanStore.MissingUndo) -> Void) {
        self.model = model
        self.request = request
        self.onComplete = onComplete
        store = model.plans
        links = model.taskLinks
        sync = model.omniRefresh
        writes = model.omniWrites
        transfer = model.taskTransfer
        _query = UIState(initialValue: request.query)
    }

    private var expired: Bool { invalidated || store.generation != request.id }
    private var available: Bool { UI.available(model) && !expired && links.issue == nil && issue == nil }

    var body: some View {
        let input = query
        return VStack(alignment: .leading, spacing: .zero) {
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                Text(preview.map { UI.confirm($0.items.count) } ?? UI.title).font(.title2.bold())
                Text(preview == nil ? UI.scope : UI.limit).font(.callout).foregroundStyle(Ink.secondary)
                if preview == nil { search.padding(.top, MistLayout.gap) }
            }.padding(Layout.headerInset)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: UI.width, height: UI.height)
        .foregroundStyle(Ink.primary).background(Ink.sheet).paperTint()
        .task(id: input) { await load(input) }
        .onChange(of: links.items) { _, _ in invalidated = true }
        .onChange(of: model.omniEnabled) { _, enabled in if !enabled { dismiss() } }
    }

    private var search: some View {
        let all = page?.eligible ?? []
        let selected = !all.isEmpty && selection == all
        return HStack(spacing: PlannerLayout.gap) {
            HStack(spacing: MistLayout.gap) {
                Image(systemName: Layout.searchIcon).foregroundStyle(Ink.secondary)
                TextField(UI.search, text: Binding(get: { query }, set: { updateQuery($0) }))
                    .textFieldStyle(.plain).accessibilityLabel(UI.search)
                if !query.isEmpty { IconButton(Layout.clearIcon, Layout.clear) { updateQuery("") } }
            }
            .padding(.horizontal, MistLayout.interval).frame(height: PlannerLayout.stripHeight)
            .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            Button(selected ? UI.clearAll : UI.selectAll) {
                selection = selected ? [] : all
            }.disabled(!available || all.isEmpty)
        }
    }

    private func updateQuery(_ input: String) {
        guard input != query else { return }
        selection.removeAll()
        page = nil
        issue = nil
        query = input
    }

    @ViewBuilder private var content: some View {
        if let problem = store.issue ?? links.issue ?? issue ?? (expired ? UI.expired : nil) {
            VStack {
                BlankState(symbol: Layout.warning, title: UI.failed, detail: problem)
                if expired || links.issue != nil || store.issue != nil {
                    Button(Layout.reload) { store.reload(); dismiss() }
                        .disabled(model.inProgress || writes.busy || transfer.busy || sync.reading != nil)
                }
            }
        } else if let preview {
            ScrollView {
                LazyVStack(spacing: .zero) {
                    ForEach(preview.items) { item in
                        details(item, expanded: true)
                        Divider()
                    }
                }.padding(.horizontal, Layout.headerInset)
            }.id(preview.id)
        } else if let page, page.query == query {
            if page.rows.isEmpty {
                BlankState(symbol: Layout.searchIcon, title: Layout.noMatch, detail: UI.search)
            } else {
                ScrollView {
                    LazyVStack(spacing: .zero) {
                        ForEach(page.rows) { row in
                            entry(row)
                            Divider()
                        }
                    }.padding(.horizontal, Layout.headerInset)
                }.id(page.query)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func entry(_ row: Cleanup.Row) -> some View {
        HStack(spacing: PlannerLayout.gap) {
            if let reason = row.protection {
                Image(systemName: UI.lock).foregroundStyle(Ink.secondary)
                details(row.item, expanded: false)
                Text(reason.rawValue).font(.callout).foregroundStyle(Ink.secondary).fixedSize()
            } else {
                Toggle(isOn: Binding(get: { selection.contains(row.id) }, set: { selected in
                    guard available, page?.eligible.contains(row.id) == true else { return }
                    if selected { selection.insert(row.id) } else { selection.remove(row.id) }
                })) {
                    details(row.item, expanded: false)
                }.toggleStyle(.checkbox).disabled(!available)
            }
        }
    }

    private func details(_ item: PlanItem, expanded: Bool) -> some View {
        let date = item.planned?.formatted(Desktop.dateFormat.year()) ?? Layout.unplanned
        let info = [item.project?.fullName ?? Layout.inbox, date, item.status.label]
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            Text(verbatim: item.title).fontWeight(.medium).lineLimit(expanded ? nil : Layout.lines)
                .help(item.title)
            Text(verbatim: info.joined(separator: Layout.separator))
                .font(.callout).foregroundStyle(Ink.secondary)
                .lineLimit(expanded ? nil : Layout.singleLine).truncationMode(.middle)
            if review?.duplicateTitles.contains(item.title) == true, let remote = item.remoteID {
                Text(verbatim: UI.identifier(remote)).font(.caption.monospaced()).foregroundStyle(Ink.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: Layout.rowHeight, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: MistLayout.interval) {
            Group {
                if sync.requiresRefresh {
                    Text(Layout.verifying)
                } else if !UI.available(model) && !expired {
                    Text(UI.busy)
                } else if let page, preview == nil && !expired {
                    Text(page.eligible.isEmpty && !page.rows.isEmpty ? UI.locked :
                        UI.totals(selection.count, page.eligible.count, page.rows.count - page.eligible.count))
                }
            }.font(.callout).foregroundStyle(Ink.secondary).monospacedDigit()
            Spacer()
            Button(PlannerLayout.cancel, role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            if let preview {
                Button(UI.back) { self.preview = nil }
                Button(UI.remove(preview.items.count), role: .destructive) { apply(preview) }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(!available)
            } else {
                Button(UI.preview) { prepare() }.themedPrimary()
                    .disabled(!available || selection.isEmpty || page == nil)
            }
        }.padding(.horizontal, Layout.headerInset).padding(.vertical, PlannerLayout.gap)
    }

    private func load(_ input: String) async {
        guard input == query, !expired, preview == nil else { return }
        let cached = review
        if cached == nil {
            do {
                try store.checkRevision(request.id)
                try links.checkRevision()
            } catch { reject(error); return }
        }
        let items = store.items, weeks = store.weeks, references = links.items, version = request.id
        let work = Task.detached(priority: .userInitiated) {
            let result = try cached ?? Cleanup.Review(items: items, weeks: weeks, links: references, version: version)
            return (result, try Cleanup.Page(result, query: input))
        }
        let result = await withTaskCancellationHandler(operation: { await work.result }, onCancel: { work.cancel() })
        guard !Task.isCancelled, input == query, !expired else { return }
        switch result {
        case .success(let (snapshot, filtered)):
            review = snapshot
            page = filtered
        case .failure(let error):
            issue = error.localizedDescription
        }
    }

    private func prepare() {
        guard available, let review, let page, page.query == query, !selection.isEmpty,
              selection.isSubset(of: page.eligible) else { return }
        do {
            preview = try review.preview(selection: selection)
            PlanArchivePolicy.log.info("Previewing missing copies, count \(selection.count, privacy: .public)")
        } catch { reject(error) }
    }

    private func apply(_ approved: Cleanup.Preview) {
        guard available, approved.id == preview?.id else {
            PlanArchivePolicy.log.warning("Rejected inactive missing copy confirmation")
            return
        }
        do { onComplete(try store.cleanMissing(approved)) }
        catch { reject(error) }
    }

    private func reject(_ error: Error) {
        invalidated = true
        issue = error.localizedDescription
        PlanArchivePolicy.log.warning("Missing copy cleanup stopped, review required")
    }
}
