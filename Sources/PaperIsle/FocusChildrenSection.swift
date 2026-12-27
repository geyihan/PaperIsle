import SwiftUI
import IsleCore
import OSLog

enum FocusChildrenUI {
    static let title = "子任务", name = "子任务名称", empty = "还没有子任务"
    static let add = "新建子任务", open = "打开原任务", complete = "完成子任务", reopen = "重开子任务"
    static let cancelled = "已取消", cancel = "取消", confirm = "确认", remoteConfirm = "确认写入 OmniFocus"
    static let saved = "子任务已保存到本机。", verified = "已在 OmniFocus 核对子任务。"
    static let localAdd = "保留上级的项目、计划日和标签。"
    static let remoteAdd = "在所列上级下新建未完成任务，保留原项目，不发送专注备注。"
    static let customerTag = "新任务将带上当前客户范围限定的标签。"
    static let keep = "保留标题并关闭", retained = "本轮保留的子任务标题"
    static let copy = "复制标题", copied = "已复制标题。", copyFailed = "复制失败，标题仍保留。"
    static let discard = "舍弃标题", discardPrompt = "舍弃保留的子任务标题？"
    static let discardDetail = "只清除本轮输入的标题，不删除任务，也不会撤销已经提交的操作。"
    static let pending = Problem("舍弃保留的标题后才能新建子任务。")
    static let toggle = "只更改此子任务的完成状态。"
    static let locked = "当前层级不支持此操作，可打开原任务核对。"
    static let previous = "上一页", next = "下一页"
    static let doneIcon = "checkmark.circle.fill", todoIcon = "circle", cancelledIcon = "minus.circle"
    static let openIcon = "arrow.up.forward.square", nestedIcon = "arrow.turn.down.right"
    static let pageSize = 6, maxIndent = 3, titleLines = 2, singleLine = 1
    static let sheetWidth: CGFloat = 356
    static func heading(_ count: Int) -> String { "\(title) (\(count))" }
    static func offset(for identity: UUID, in rows: [FocusChildrenHierarchy.Row]) -> Int? {
        guard let index = rows.firstIndex(where: { $0.item.reviewIdentity == identity }) else { return nil }
        return (index / pageSize) * pageSize
    }
    static func range(_ page: ArraySlice<FocusChildrenHierarchy.Row>) -> String {
        "\(page.startIndex + LocalTaskTree.Rule.rootDepth)–\(page.endIndex)"
    }
}

/// Key only on the source snapshot and authorization. The clock and the note
/// editor must not invalidate the hierarchy or the current page.
struct FocusChildrenSection: View {
    private typealias UI = FocusChildrenUI
    private struct Key: Equatable {
        let session, version: UUID
        let enabled: Bool
        let permit: UUID?
        let unavailable: Bool
        let links: Data
        let linksAvailable: Bool
    }
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    private let item: PlanItem
    private let session: FocusSessionState

    @UIState private var loaded: Key?
    @UIState private var snapshot: FocusChildrenSnapshot?
    @UIState private var offset = Int.zero
    @UIState private var reveal: UUID?
    @UIState private var selection: FocusChildrenAction?
    @UIState private var notice: String?
    @UIState private var issue: String?
    @UIState private var opening = false

    init(model: Workspace, item: PlanItem, session: FocusSessionState) {
        self.model = model
        self.item = item
        self.session = session
        store = model.plans
        links = model.taskLinks
        sync = model.omniRefresh
        writes = model.omniWrites
    }

    private var remote: Bool { item.origin == .omniFocus }
    private var context: FocusChildrenScope {
        FocusChildrenScope(session: session, group: store.preferences.group)
    }
    private var key: Key {
        Key(session: session.id, version: store.generation, enabled: model.omniEnabled,
            permit: remote ? sync.permit.identity : nil, unavailable: store.issue != nil,
            links: links.reportDigest, linksAvailable: links.issue == nil)
    }
    private var blocked: Bool {
        writes.busy || sync.reading != nil || (remote && (sync.requiresRefresh || !model.companionEnabled))
    }

    var body: some View {
        if item.origin != .markdown {
            let current = key
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                if selection == nil { FocusChildrenRescue(session: session) }
                if !context.known {
                    Text(FocusPolicy.unverifiedScope.message).font(.caption).foregroundStyle(Ink.secondary)
                } else if remote && !current.enabled {
                    Text(ExtensionPreferences.unavailable.message).font(.caption).foregroundStyle(Ink.secondary)
                } else if current == loaded {
                    if let snapshot {
                        content(snapshot, version: current.version)
                            .disabled(opening || model.inProgress)
                    } else {
                        Text(PlanOutlineUI.unavailable).font(.caption).foregroundStyle(Ink.secondary)
                    }
                } else { ProgressView().controlSize(.mini) }
                if let issue { Text(verbatim: issue).font(.caption).foregroundStyle(.red) }
                else if remote && sync.requiresRefresh {
                    Text(OmniWritePolicy.pending.message).font(.caption).foregroundStyle(Ink.secondary)
                } else if let notice { Text(verbatim: notice).font(.caption).foregroundStyle(Ink.secondary) }
            }
            .task(id: current) { await load(current) }
            .sheet(item: $selection) { request in
                FocusChildrenConfirmation(model: model, store: store, sync: sync, links: links,
                                          request: request, draft: session.childDraft) { saved in
                    selection = nil
                    guard model.focusSession?.id == current.session else { return }
                    issue = nil
                    notice = saved.origin == .local ? UI.saved : UI.verified
                    let identity = saved.reviewIdentity
                    if loaded == key, let rows = self.snapshot?.rows, let position = UI.offset(for: identity, in: rows) {
                        offset = position
                        reveal = nil
                    } else {
                        // The write may finish before the new outline arrives.
                        reveal = identity
                    }
                }
            }
        }
    }

    private func load(_ requested: Key) async {
        guard requested != loaded else { return }
        let root = item
        if loaded?.session != requested.session {
            offset = .zero
            reveal = nil
            issue = nil
            notice = nil
            selection = nil
        }
        let context = self.context
        guard !requested.unavailable, context.known, !remote || requested.enabled,
              root.id == session.taskID, root.reviewIdentity == session.reviewIdentity else {
            snapshot = nil
            loaded = requested
            return
        }
        let items = store.items, scope = store.preferences.workScope
        let catalog = requested.enabled ? store.catalog : nil
        let associations = links.items, lastSync = store.lastSync
        let work = Task.detached(priority: .userInitiated) {
            try FocusChildrenSnapshot(root: root, items: items, catalog: catalog, scope: scope, context: context,
                                      links: associations, lastSync: lastSync, linksAvailable: requested.linksAvailable)
        }
        do {
            let next = try await withTaskCancellationHandler(operation: { try await work.value },
                                                             onCancel: { work.cancel() })
            guard !Task.isCancelled, requested == key, model.focusSession?.id == requested.session else { return }
            if let reveal, let position = UI.offset(for: reveal, in: next.rows) { offset = position }
            else if offset >= next.rows.count { offset = .zero }
            reveal = nil
            snapshot = next
        } catch {
            guard !Task.isCancelled, requested == key else { return }
            snapshot = nil
            PlanArchivePolicy.log.warning("Focus child snapshot unavailable")
        }
        loaded = requested
    }

    @ViewBuilder private func content(_ data: FocusChildrenSnapshot, version: UUID) -> some View {
        let page = data.rows.dropFirst(offset).prefix(UI.pageSize)
        HStack(spacing: MistLayout.gap) {
            Text(UI.heading(data.rows.count)).font(.caption.weight(.semibold)).foregroundStyle(Ink.secondary)
            Spacer(minLength: .zero)
            IconButton(UI.openIcon, UI.open) { perform(.open, item, data, version) }
            Button(UI.add) { perform(.add, item, data, version) }
                .controlSize(.small)
                .disabled(blocked || !data.canAdd(item) || session.childDraft.hasPendingDraft)
                .help(session.childDraft.hasPendingDraft ? UI.pending.message : (data.canAdd(item) ? UI.add : UI.locked))
        }
        if data.rows.isEmpty {
            Text(UI.empty).font(.caption).foregroundStyle(Ink.secondary)
        }
        ForEach(page) { row in
            child(row, data: data, version: version)
        }
        if data.rows.count > UI.pageSize {
            HStack {
                Button(UI.previous) { offset = max(.zero, page.startIndex - UI.pageSize) }
                    .disabled(page.startIndex == .zero)
                Text(UI.range(page)).font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
                Button(UI.next) { offset = page.endIndex }.disabled(page.endIndex == data.rows.count)
            }.controlSize(.small)
        }
    }

    private func child(_ row: FocusChildrenHierarchy.Row, data: FocusChildrenSnapshot, version: UUID) -> some View {
        let child = row.item, done = child.status == .done, cancelled = child.status == .cancelled
        let hint = done ? UI.reopen : UI.complete
        return HStack(spacing: MistLayout.gap) {
            Button { perform(.toggle, child, data, version) } label: {
                Image(systemName: cancelled ? UI.cancelledIcon : (done ? UI.doneIcon : UI.todoIcon))
                    .foregroundStyle(done ? Ink.completion : Ink.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(cancelled ? UI.cancelled : hint)
            .accessibilityValue(child.title)
            .disabled(blocked || !data.canToggle(child))
            .help(data.canToggle(child) ? hint : UI.locked)
            Button { perform(.open, child, data, version) } label: {
                VStack(alignment: .leading, spacing: MistLayout.compact) {
                    if row.depth > .zero, let parent = data.parentTitle(row.parentID) {
                        Label { Text(verbatim: parent) } icon: { Image(systemName: UI.nestedIcon) }
                            .font(.caption2).lineLimit(UI.singleLine).foregroundStyle(Ink.secondary)
                    }
                    Text(verbatim: child.title).font(.callout).fontWeight(row.hasChildren ? .semibold : .regular)
                        .lineLimit(UI.titleLines).multilineTextAlignment(.leading)
                        .strikethrough(done || cancelled).foregroundStyle(cancelled ? Ink.secondary : Ink.primary)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(child.title).accessibilityHint(UI.open)
            if data.canAdd(child) {
                IconButton(PlanOutlineUI.insert, UI.add) { perform(.add, child, data, version) }
                    .accessibilityHint(child.title).disabled(blocked || session.childDraft.hasPendingDraft)
            }
        }
        .padding(.leading, CGFloat(min(UI.maxIndent, row.depth)) * MistLayout.interval)
    }

    private func perform(_ kind: FocusChildrenAction.Kind, _ target: PlanItem,
                         _ data: FocusChildrenSnapshot, _ version: UUID) {
        guard !opening, selection == nil else { return }
        issue = nil
        notice = nil
        do {
            let request = try FocusChildrenAction(kind, item: target, snapshot: data, version: version,
                                                  model: model, session: session)
            if kind == .add { try session.childDraft.begin(request.id) }
            guard kind == .open else { selection = request; return }
            opening = true
            Task { @MainActor in
                defer { opening = false }
                do { try await request.open(in: model) }
                catch { rejected(error) }
            }
        } catch { rejected(error) }
    }

    private func rejected(_ error: Error) {
        issue = error.localizedDescription
        PlanArchivePolicy.log.warning("Focus child action rejected")
    }
}

private struct FocusChildrenConfirmation: View {
    private typealias UI = FocusChildrenUI
    let model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var sync: OmniRefreshController
    @ObservedObject var links: TaskLinkStore
    let request: FocusChildrenAction
    let draft: FocusChildrenDraft
    let saved: (PlanItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var invalid: String?
    @UIState private var busy = false
    @UIState private var issue: String?
    @UIState private var unconfirmed: String?

    private var blocked: String? {
        unconfirmed ?? request.confirmationIssue(store: store, sync: sync, links: links)
    }

    var body: some View {
        let adding = request.kind == .add
        let remote = request.item.origin == .omniFocus
        let warning = blocked
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(adding ? UI.add : (request.item.status == .done ? UI.reopen : UI.complete)).font(.headline)
            Text(request.item.origin.label).font(.caption).foregroundStyle(Ink.secondary)
            Text(verbatim: request.item.title).lineLimit(UI.titleLines).help(request.item.title)
            if adding {
                TextField(UI.name, text: Binding(get: {
                    draft.owner == request.id ? draft.title : String()
                }, set: { value in
                    guard !busy, blocked == nil else { return }
                    do {
                        try draft.edit(value, for: request.id)
                        invalid = nil
                        issue = nil
                    } catch { invalid = error.localizedDescription }
                })).disabled(warning != nil)
            }
            Text(adding ? (remote ? UI.remoteAdd : UI.localAdd) : UI.toggle)
                .font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            if adding && remote && request.context.filter.customer?.tagID != nil {
                Text(UI.customerTag).font(.callout).foregroundStyle(Ink.secondary)
            }
            if let error = warning ?? invalid ?? issue { Text(verbatim: error).font(.callout).foregroundStyle(.red) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(adding && draft.hasPendingDraft ? UI.keep : UI.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(remote ? UI.remoteConfirm : UI.confirm) { submit() }
                    .mistPrimaryAction()
                    .disabled(warning != nil || (adding && (draft.owner != request.id || invalid != nil || !draft.hasPendingDraft)))
            }
        }
        .padding(PlannerLayout.margin).frame(width: UI.sheetWidth)
        .mistSheet().foregroundStyle(Ink.primary)
        .disabled(busy).interactiveDismissDisabled(busy)
    }

    private func submit() {
        guard !busy, invalid == nil, blocked == nil else { return }
        let adding = request.kind == .add
        let name: String
        do { name = adding ? try draft.start(request.id) : String() }
        catch { issue = error.localizedDescription; return }
        busy = true
        issue = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                let result = try await request.submit(name, in: model)
                if adding { draft.finish(request.id, saved: true) }
                saved(result)
            }
            catch {
                if adding { draft.finish(request.id, saved: false) }
                if request.item.origin == .omniFocus, sync.requiresRefresh {
                    unconfirmed = error.localizedDescription
                } else { issue = error.localizedDescription }
                PlanArchivePolicy.log.warning("Focus child save not confirmed")
            }
        }
    }
}
