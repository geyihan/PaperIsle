import SwiftUI
import IsleCore

enum MaterialReviewUI {
    static let title = "任务与资料"
    static let prefix = "复核资料 · "
    static let duplicate = Problem("已为此版本建立复核任务，无需重复创建。")
    static let width: CGFloat = 780, height: CGFloat = 550, narrow: CGFloat = 580, short: CGFloat = 410
    static let column: CGFloat = 224
    static let maxRows = 100
    static let lines = 3
    static let debounce = Duration.milliseconds(150)
    static func menu(_ count: Int) -> String { count == 0 ? title + "…" : "\(title)… · \(count) 条更新" }

    enum Tab: String, CaseIterable {
        case all = "全部关联", updates = "有更新", suggestions = "找资料"
    }
    struct Query: Equatable, Sendable {
        let session: UUID
        let tab: Tab
        let text: String
        let limit: Int
    }
    struct Option: Identifiable, Sendable {
        enum ID: Hashable, Sendable { case task(UUID), link(MaterialReviewIndex.Link) }
        let id: ID
        let title: String
        let detail: String
        let row: MaterialReviewPage.Row?
    }
}

extension MaterialReviewSession {
    func options(_ query: MaterialReviewUI.Query) throws -> [MaterialReviewUI.Option] {
        guard query.session == id, query.limit > .zero else { throw Rule.stale }
        try PlanPolicy.checkInput(query.text, "筛选", limit: Policy.maxQuery)
        let index = page.index, text = query.text.clean
        var result = [MaterialReviewUI.Option]()
        if query.tab == .suggestions {
            for item in index.tasks {
                try Task.checkCancellation()
                let detail = item.project?.fullName ?? item.origin.label
                guard text.isEmpty || item.title.localizedCaseInsensitiveContains(text) ||
                        detail.localizedCaseInsensitiveContains(text) else { continue }
                result.append(.init(id: .task(item.id), title: item.title, detail: detail, row: nil))
                if result.count > query.limit { break }
            }
        } else {
            for row in query.tab == .updates ? page.changed : page.rows {
                try Task.checkCancellation()
                let entry = index.entries[row.id.key]
                let title = entry?.doc.title ?? MaterialPolicy.unavailable
                let owner = index.name(row.id.owner)
                guard text.isEmpty || title.localizedCaseInsensitiveContains(text) ||
                        owner.localizedCaseInsensitiveContains(text) else { continue }
                result.append(.init(id: .link(row.id), title: title,
                                    detail: "\(row.state.rawValue) · \(owner)", row: row))
                if result.count > query.limit { break }
            }
        }
        return result
    }
}

struct MaterialReviewSheet: View {
    typealias UI = MaterialReviewUI
    private struct Request: Equatable {
        let stamp: MaterialReviewStamp
        let reload: UUID
    }
    @ObservedObject var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    private let customer: OmniCustomerScope?
    @Environment(\.dismiss) private var dismiss
    @UIState private var session: MaterialReviewSession?
    @UIState private var reload = UUID()
    @UIState private var tab = UI.Tab.all
    @UIState private var query = ""
    @UIState private var limit = UI.maxRows
    @UIState private var selected: UI.Option.ID?
    @UIState private var options = [UI.Option]()
    @UIState private var shown: UI.Query?
    @UIState private var issue: String?
    @UIState private var feedback: String?
    @UIState private var clearAll = false
    @UIState private var operation: Task<Void, Never>?

    init(model: Workspace, customer: OmniCustomerScope?) {
        self.model = model
        self.customer = customer
        store = model.plans
        sync = model.omniRefresh
        writes = model.omniWrites
    }

    private var request: Request {
        Request(stamp: MaterialReviewStamp(model, customer: customer), reload: reload)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack {
                Text(UI.title).font(.title2.bold())
                Spacer()
                Picker(UI.title, selection: $tab) {
                    ForEach(UI.Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if let session, session.stamp == request.stamp, !session.stamp.enabled || session.permit.current {
                content(session).id(session.id)
            } else if issue == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { Spacer() }
            if let issue { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
            if let feedback { Text(feedback).foregroundStyle(.secondary) }
            Divider()
            HStack {
                if let session, session.stamp == request.stamp, session.page.journal.count > .zero,
                   !session.stamp.enabled || session.permit.current {
                    Button("清空核对记录…", role: .destructive) { clearAll = true }
                        .confirmationDialog("清空所有工作范围的核对记录和已保留的旧正文？", isPresented: $clearAll) {
                            Button("清空本机核对记录", role: .destructive) {
                                perform("已清空核对记录。") { try await session.save(.clear, in: model) }
                            }
                        } message: { Text("包括未挂载和已解除关联的资料。任务、原文和关联将保留。") }
                }
                Spacer()
                if operation != nil { ProgressView().controlSize(.small) }
                Button("刷新") { reload = UUID() }.keyboardShortcut("r")
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(minWidth: UI.narrow, idealWidth: UI.width, minHeight: UI.short, idealHeight: UI.height)
        .disabled(operation != nil)
        .interactiveDismissDisabled(operation != nil)
        .task(id: request) { [request] in await load(request) }
        .task(id: session?.id) { if let session { await watch(session) } }
        .onChange(of: tab) { _, _ in selected = nil; query = ""; limit = UI.maxRows }
        .onChange(of: query) { _, _ in
            selected = nil
            limit = UI.maxRows
            if session != nil { issue = nil }
        }
        .onDisappear { operation?.cancel() }
    }

    private func content(_ current: MaterialReviewSession) -> some View {
        let page = current.page
        let filter = UI.Query(session: current.id, tab: tab, text: query, limit: limit)
        return VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Text("\(page.index.customerLabel ?? "当前工作范围") · \(page.changed.count) 条关联更新 · 影响 \(page.affected.count) 项任务")
                .lineLimit(1).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: PlannerLayout.gap) {
                VStack {
                    TextField(tab == .suggestions ? "筛选任务或项目" : "筛选资料、任务或项目", text: $query)
                    if shown == filter {
                        List(selection: $selected) {
                            ForEach(options.prefix(limit)) { option in
                                VStack(alignment: .leading) {
                                    Text(option.title).lineLimit(1)
                                    Text(option.detail).foregroundStyle(.secondary).font(.caption).lineLimit(1)
                                }.tag(option.id)
                            }
                        }
                        .overlay { if options.isEmpty { Text("没有匹配项").foregroundStyle(.secondary) } }
                        if options.count > limit { Button("显示更多") { limit += UI.maxRows } }
                    } else { ProgressView().frame(maxHeight: .infinity) }
                }.frame(width: UI.column)
                Divider()
                if shown == filter, let option = options.first(where: { $0.id == selected }) {
                    MaterialReviewDetail(model: model, session: current, option: option, perform: perform)
                        .id(option.id)
                } else {
                    Text(tab == .suggestions ? "选择任务，再指定一个知识库查找补充资料。" :
                            "选择一条关联核对资料。首次跟踪从当前版本开始，默认仅保存摘要。")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: filter) {
            do {
                if !filter.text.isEmpty { try await Task.sleep(for: UI.debounce) }
                let matches = try await MaterialReviewPage.background { try current.options(filter) }
                options = matches
                shown = filter
            } catch {
                if !Task.isCancelled { options = []; shown = filter; issue = error.localizedDescription }
            }
        }
    }

    private func load(_ target: Request) async {
        session = nil
        options = []
        shown = nil
        issue = nil
        clearAll = false
        do {
            let result = try await MaterialReviewSession.load(model, stamp: target.stamp)
            if target == request && !Task.isCancelled { session = result }
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    private func watch(_ current: MaterialReviewSession) async {
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [store] in try await store.monitorRevision(current.stamp.version) }
                if current.stamp.enabled {
                    group.addTask { [links = model.taskLinks] in try await links.monitorRevision() }
                }
                group.addTask { [home = model.files.home] in try await current.page.journal.monitor(home: home) }
                group.addTask { [files = model.files] in try await current.stamp.monitorAccess(files) }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            // An external change during a failed operation must also retire the
            // preview. Our own successful publication schedules a fresh load.
            guard !Task.isCancelled, session?.id == current.id else { return }
            session = nil
            clearAll = false
            options = []
            shown = nil
            issue = MaterialReviewPolicy.stale.message
        }
    }

    private func perform(_ success: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        feedback = nil
        issue = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                try await work()
                guard !Task.isCancelled else { return }
                feedback = success
                reload = UUID()
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}
