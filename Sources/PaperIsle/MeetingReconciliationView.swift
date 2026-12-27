import SwiftUI
import IsleCore
import OSLog

enum MeetingReconciliationUI {
    typealias Row = MeetingReconciliation.Row
    static let title = "核对行动项关联", open = title + "…"
    static let hint = "重新核对会读取所选日历当日的会议、本篇纪要、本机计划和 OmniFocus 同步副本。单独确认回填后才会修改纪要，不会修改或重发任务。"
    static let empty = "本篇纪要没有行动项关联记录。"
    static let select = "选择一条关联查看详情。", refresh = "重新核对"
    static let loading = "正在核对行动项…", saving = "正在保存更改…"
    static let stale = "会议、纪要、权限或任务记录已变化，请重新核对。"
    static let failed = "无法确认保存结果，请重新核对本机关联。"
    static let actionState = "行动项状态", unknownState = "状态待核对"
    static let lastSync = "上次同步 ", noSync = "暂无可用的同步时间"
    static let syncFormat = OmniSyncUI.date.year()
    static let readOnly = "纪要只读，无法回填。"
    static let editing = "纪要正在编辑器中打开。关闭编辑标签并重新核对后可回填。"
    static let preview = "预览单行回填…", preparing = "正在生成单行预览…"
    static let before = "回填前", after = "回填后"
    static let check = "确认勾选此行", uncheck = "确认取消勾选此行"
    static let singleLineHint = "只修改这一行的复选框，任务状态保持不变。"
    static let previewFailed = "无法生成回填预览。请核对纪要原文和任务状态，再重新核对关联。"
    static let writeFailed = "无法确认回填结果。请先核对纪要原文和任务状态。"
    static let recoverPosition = "核对后请重新定位行动项。"
    static let written = "已回填这一行的复选框。"
    static let original = "纪要位置", task = "关联任务", choose = "选择当前纪要中的行动项"
    static let candidate = "原文已改动。以下同名行仅供核对，尚未重新定位。"
    static let ambiguous = "存在同名行，无法唯一定位原行动项。"
    static let missing = "当前纪要中未找到原行动项。"
    static let claim = "确认认领", relocate = "确认重新定位", unlink = "解除关联"
    static let claimHint = "确认后，本条记录将关联到这个任务实例。"
    static let moveHint = "任务已从收件箱移入项目。确认后，将按当前项目和任务实例更新本机关联。"
    static let localMove = "本机任务已移入项目。可解除原行动项关联，任务及其项目保持不变。"
    static let restrictedLocal = "无法在当前范围内核对本机任务。若已更改项目，可先恢复原项目再核对关联。"
    static let detached = "原文档链接已移除，原任务实例仍可核实。只解除旧行动项关联，保留任务和现有链接。"
    static let historical = "已在历史记录中核实原任务实例。只解除旧行动项关联，不改动历史记录或当前任务。"
    static let refreshed = "原任务和文档链接仍在，原执行实例已不在同步副本中。只解除旧行动项关联，不认领当前实例。"
    static let relocateHint = "只更新本条关联在纪要中的位置，任务及原文保持不变。"
    static let unlinkHint = "只删除这一条本机行动项关联。纪要、任务和文档任务链接都会保留。"
    static let deletedLocal = "原本机任务已删除"
    static let deletedLocalHint = "原本机任务已不在已保存的计划中。确认后只解除这条行动项关联，保留纪要、其他任务和链接。"
    static let orphaned = "原任务和链接均未找到。请先人工核对本机计划及 OmniFocus，确认宿主没有原任务，否则可能重复创建。"
    static let verified = "我已核对，未找到原任务", release = "释放孤立占位"
    static let releaseHint = "只释放这一条本机占位，不删除纪要、任务或链接，不会重发任务。若原任务仍存在，后续创建可能产生重复任务。"
    static let released = "本机孤立占位已释放。"
    static let claimed = "已认领任务实例。", relocated = "已更新原文位置。", unlinked = "已解除本条行动项关联。"
    static let width: CGFloat = 680, sidebar: CGFloat = 164
    static let codeLength = 8, titleLines = 2
    static let divider = " · ", lineBreak = "\n"

    static func previewTitle(_ line: Int) -> String { "回填纪要第 \(line) 行" }

    struct Checkbox {
        let label: String
        let syncText: String?
        let desiredChecked: Bool?
        let readOnly: Bool

        init(row: Row, label: String?, desiredChecked: Bool?, synced: Date?, writable: Bool) {
            let date = (try? PlanPolicy.validateDate(synced)) != nil ? synced : nil
            syncText = row.remote ? (date.map { lastSync + $0.formatted(syncFormat) } ?? noSync) : nil
            self.label = label ?? unknownState
            readOnly = !writable
            guard writable, label?.clean.isEmpty == false, !row.remote || date != nil,
                  row.status == .bound, row.instance != nil,
                  case .exact(let match) = row.location, match.id == row.line,
                  let desiredChecked, match.checked != desiredChecked else {
                self.desiredChecked = nil
                return
            }
            self.desiredChecked = desiredChecked
        }
    }

    // The sheet only retains the two physical lines, never the full patched note.
    struct Preview: Identifiable, Sendable {
        let id = UUID()
        let before: String
        let after: String
    }

    static func node(_ row: Row) -> String {
        "原第 \(row.line) 行" + divider + String(row.id.uuidString.prefix(codeLength))
    }

    static func line(_ value: MeetingActionLocator.Row) -> String {
        let check = value.checked ? "已勾选" : "未勾选"
        return "第 \(value.id) 行" + divider + check + divider + value.title
    }

    static func origin(_ row: Row) -> String {
        row.remote ? PlanOrigin.omniFocus.label : PlanOrigin.local.label
    }

    static func taskDetails(_ row: Row) -> String {
        if row.remoteUnlink != nil, let instance = row.instance {
            return origin(row) + divider + "原任务实例 " + instance.uuidString
        }
        guard let title = row.taskTitle, let instance = row.instance else { return origin(row) }
        guard row.status != .moved || row.project?.isEmpty == false else { return stale }
        let project = row.project ?? (row.remote ? OmniSyncUI.inbox : PlanGroup.project.unassigned)
        return [title, origin(row) + divider + project, "任务实例 " + instance.uuidString].joined(separator: lineBreak)
    }

    static func status(_ row: Row) -> String {
        switch row.status {
        case .bound: "已关联"
        case .claimable: "待认领"
        case .moved: "已移入项目"
        case .pending: "提交待核对"
        case .orphaned: "孤立占位"
        case .missing: row.deletedLocal ? deletedLocal : "原任务或链接缺失"
        case .replaced: "任务实例已更换"
        case .restricted: "当前范围不可用"
        case .unsynced: "等待同步"
        }
    }

    static func unlinkExplanation(_ row: Row) -> String {
        switch row.remoteUnlink {
        case .detached: detached
        case .historical: historical
        case .refreshed: refreshed
        case nil: row.deletedLocal ? deletedLocalHint : (!row.remote && row.status == .moved ? localMove : unlinkHint)
        }
    }

    static func explanation(_ row: Row) -> String {
        if row.remoteUnlink != nil { return unlinkExplanation(row) }
        return switch row.status {
        case .bound: "已核对原任务实例。"
        case .claimable: claimHint
        case .moved: row.remote ? moveHint : localMove
        case .pending: "结果尚未确认。请先在纪要的任务关联中核对原提交，避免重复创建。"
        case .orphaned: orphaned
        case .missing: row.deletedLocal ? deletedLocalHint : "无法核实原任务或原链接，已保留关联。"
        case .replaced: "当前任务与原来记录的实例不一致，不能按同名任务认领。"
        case .restricted: row.remote ? "无法在当前授权和工作范围内核对原任务。" : restrictedLocal
        case .unsynced: "请先在计划中心同步 OmniFocus，再核对原任务。"
        }
    }
}

/// This entry point stays available even if no unchecked actions remain.
struct MeetingReconciliationView: View {
    @ObservedObject var model: Workspace
    let key: EntryKey
    let meeting: Meeting
    let request: MeetingRequest
    let book: MeetingBook
    @UIState private var showing = false

    var body: some View {
        Button(MeetingReconciliationUI.open) { showing = true }
            .sheet(isPresented: $showing) {
                MeetingReconciliationSheet(model: model, key: key, meeting: meeting, request: request, book: book)
            }
    }
}

private struct MeetingReconciliationSheet: View {
    typealias UI = MeetingReconciliationUI
    typealias Page = MeetingReconciliation
    @ObservedObject var model: Workspace
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var writes: OmniWriteback
    @ObservedObject private var transfer: TaskTransfer
    let key: EntryKey
    let meeting: Meeting
    let request: MeetingRequest
    let book: MeetingBook
    @Environment(\.dismiss) private var dismiss
    @UIState private var revision = UUID()
    @UIState private var page: Page?
    @UIState private var selected: UUID?
    @UIState private var issue: String?
    @UIState private var feedback: String?
    @UIState private var saving: Task<Void, Never>?

    init(model: Workspace, key: EntryKey, meeting: Meeting, request: MeetingRequest, book: MeetingBook) {
        self.model = model
        self.key = key
        self.meeting = meeting
        self.request = request
        self.book = book
        plans = model.plans
        links = model.taskLinks
        sync = model.omniRefresh
        writes = model.omniWrites
        transfer = model.taskTransfer
    }

    var body: some View {
        let current = page?.current(model) ?? true
        VStack(alignment: .leading, spacing: MeetingUI.gap) {
            Text(UI.title).font(.title2.bold())
            Text(UI.hint).font(.callout).foregroundStyle(.secondary)
            Group {
                if !current {
                    Text(UI.stale).foregroundStyle(.red)
                } else if let page {
                    content(page, version: revision)
                        .id(revision)
                } else if let issue {
                    Text(verbatim: issue).foregroundStyle(.red)
                } else {
                    ProgressView(saving == nil ? UI.loading : UI.saving)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let feedback { Text(verbatim: feedback).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Button(UI.refresh) { reload() }
                Spacer()
                Button(MeetingUI.close) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(MeetingUI.inset)
        .frame(minWidth: MeetingUI.minimumWidth, idealWidth: UI.width,
               minHeight: MeetingUI.minimumHeight, idealHeight: MeetingUI.height)
        .disabled(saving != nil)
        .interactiveDismissDisabled(saving != nil)
        .task(id: revision) { [revision] in await load(revision) }
        .onChange(of: current) { _, valid in if !valid { invalidate() } }
        .onDisappear { saving?.cancel() }
    }

    private func content(_ snapshot: Page, version: UUID) -> some View {
        HStack(alignment: .top, spacing: MeetingUI.gap) {
            if snapshot.rows.isEmpty { Text(UI.empty).foregroundStyle(.secondary) }
            else {
                List(snapshot.rows, selection: $selected) { row in
                    VStack(alignment: .leading, spacing: MeetingUI.small) {
                        Text(verbatim: UI.node(row)).font(.caption.monospacedDigit())
                        Text(verbatim: row.taskTitle ?? UI.origin(row)).lineLimit(UI.titleLines)
                        Text(verbatim: UI.status(row) + UI.divider + (snapshot.states[row.id]?.label ?? UI.unknownState))
                            .font(.callout).foregroundStyle(.secondary)
                    }.tag(row.id)
                }.frame(width: UI.sidebar)
                if let row = snapshot.rows.first(where: { $0.id == selected }) {
                    let state = snapshot.states[row.id]
                    let checkbox = UI.Checkbox(row: row, label: state?.label, desiredChecked: state?.desiredChecked,
                                               synced: snapshot.synced, writable: snapshot.writable)
                    MeetingReconciliationDetail(row: row, checkbox: checkbox, editing: snapshot.editing,
                                                destination: model.materialEntry(key), preview: {
                        guard checkbox.desiredChecked != nil else { return nil }
                        return await preview(row.id, in: snapshot, version: version)
                    }, writeCheckbox: {
                        guard checkbox.desiredChecked != nil,
                              active(row.id, in: snapshot, version: version) else { return }
                        writeCheckbox(row.id, in: snapshot)
                    }) { action in
                        guard action.id == row.id, active(row.id, in: snapshot, version: version) else { return }
                        commit(action, in: snapshot)
                    }.id(row.id)
                } else {
                    Text(UI.select).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
            }
        }.task {
            do { try await snapshot.monitor(model) }
            catch {
                guard !Task.isCancelled, revision == version, page != nil else { return }
                invalidate()
            }
        }
    }

    private func active(_ id: UUID, in snapshot: Page, version: UUID) -> Bool {
        guard selected == id, version == revision, page != nil, saving == nil else { return false }
        guard snapshot.current(model) else { invalidate(); return false }
        return true
    }

    private func invalidate() {
        page = nil
        feedback = nil
        issue = UI.stale
        MeetingPolicy.log.warning("Meeting action review invalidated")
    }

    private func reload(_ message: String? = nil) {
        page = nil
        issue = nil
        feedback = message
        revision = UUID()
    }

    private func load(_ version: UUID) async {
        do {
            let result = try await Page.load(model: model, key: key, meeting: meeting, request: request, book: book)
            guard !Task.isCancelled, revision == version else { return }
            if !result.rows.contains(where: { $0.id == selected }) { selected = result.rows.first?.id }
            page = result
        } catch {
            guard !Task.isCancelled, revision == version else { return }
            MeetingPolicy.log.warning("Meeting action review unavailable")
            let safe = [MeetingActionLedgerPolicy.unavailable, MeetingActionPolicy.invalid, MeetingPolicy.unavailable]
            issue = safe.first { $0.message == (error as? Problem)?.message }?.message ?? UI.stale
        }
    }

    private func preview(_ id: UUID, in snapshot: Page, version: UUID) async -> UI.Preview? {
        guard active(id, in: snapshot, version: version) else { return nil }
        do {
            let lines = try await MaterialReviewPage.background {
                let patch = try snapshot.preview(id)
                return UI.Preview(before: patch.before, after: patch.after)
            }
            guard !Task.isCancelled, active(id, in: snapshot, version: version) else { return nil }
            return lines
        } catch {
            guard !Task.isCancelled, active(id, in: snapshot, version: version) else { return nil }
            page = nil
            feedback = nil
            issue = UI.previewFailed
            MeetingPolicy.log.warning("Stopped meeting checkbox preview")
            return nil
        }
    }

    private func writeCheckbox(_ id: UUID, in snapshot: Page) {
        save(failure: UI.writeFailed) {
            try await snapshot.writeCheckbox(id, model: model)
            return UI.written
        }
    }

    private func commit(_ action: Page.Action, in snapshot: Page) {
        save(failure: UI.failed) {
            try await snapshot.commit(action, model: model)
            switch action {
            case .claim: return UI.claimed
            case .relocate: return UI.relocated
            case .unlink: return UI.unlinked
            case .release: return UI.released
            }
        }
    }

    private func save(failure: String, operation: @escaping @MainActor () async throws -> String) {
        // Retire the preview and its monitor before our own publication.
        page = nil
        issue = nil
        feedback = nil
        saving = Task { @MainActor in
            defer { saving = nil }
            do {
                let message = try await operation()
                guard !Task.isCancelled else { return }
                reload(message)
            } catch {
                let partial = (error as? Problem)?.message == Page.partial.message
                let message = partial ? Page.partial.message + UI.recoverPosition : failure
                guard !Task.isCancelled else {
                    if partial { model.errorMessage = message }
                    return
                }
                issue = message
                MeetingPolicy.log.warning("Stopped meeting action reconciliation")
            }
        }
    }
}

private struct MeetingReconciliationDetail: View {
    typealias UI = MeetingReconciliationUI
    typealias Action = MeetingReconciliation.Action
    let row: MeetingReconciliation.Row
    let checkbox: UI.Checkbox
    let editing: Bool
    let destination: Entry?
    let preview: () async -> UI.Preview?
    let writeCheckbox: () -> Void
    let commit: (Action) -> Void
    @UIState private var line: Int?
    @UIState private var pending: Action?
    @UIState private var verified = false
    @UIState private var preparing = false
    @UIState private var prepared: UI.Preview?

    private var target: MeetingActionLocator.Row? { row.choices.first { $0.id == line } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MeetingUI.small) {
                Text(UI.original).font(.headline)
                Text(verbatim: UI.node(row)).foregroundStyle(.secondary)
                location
                Divider()
                Text(UI.actionState).font(.headline)
                Text(verbatim: checkbox.label)
                if let syncText = checkbox.syncText {
                    Text(verbatim: syncText).font(.callout).foregroundStyle(.secondary)
                }
                if checkbox.readOnly {
                    Text(editing ? UI.editing : UI.readOnly).font(.callout).foregroundStyle(.secondary)
                } else if checkbox.desiredChecked != nil {
                    if preparing { ProgressView(UI.preparing) }
                    else { Button(UI.preview) { preparing = true } }
                }
                Divider()
                Text(UI.task).font(.headline)
                Text(verbatim: UI.taskDetails(row)).textSelection(.enabled)
                Text(verbatim: UI.explanation(row)).font(.callout).foregroundStyle(.secondary)
                if row.status == .claimable || (row.status == .moved && row.remote && row.project?.isEmpty == false),
                   row.instance != nil, row.taskTitle != nil {
                    Button(UI.claim) { pending = .claim(row.id) }
                }
                if !row.choices.isEmpty { relocate }
                if row.canUnlink {
                    Divider()
                    Button(UI.unlink, role: .destructive) { pending = .unlink(row.id) }
                }
                if row.status == .orphaned {
                    Divider()
                    Toggle(UI.verified, isOn: $verified).toggleStyle(.checkbox)
                    Button(UI.release, role: .destructive) { pending = .release(row.id) }
                        .disabled(!verified)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(preparing)
        .task(id: preparing) {
            guard preparing else { return }
            defer { preparing = false }
            prepared = await preview()
        }
        .sheet(item: $prepared) { lines in
            MeetingCheckboxConfirmation(line: row.line, before: lines.before, after: lines.after,
                                        checkbox: checkbox, destination: destination, cancel: { prepared = nil }) {
                guard prepared?.id == lines.id else { return }
                prepared = nil
                writeCheckbox()
            }
        }
        .alert(confirmation, isPresented: Binding(get: { pending != nil },
            set: { if !$0 { pending = nil } }), presenting: pending) { action in
            Button(MeetingSubmissionUI.cancel, role: .cancel) { verified = false }
            Button(confirmation, role: action == .unlink(row.id) || action == .release(row.id) ? .destructive : nil) {
                if case .release = action {
                    guard row.status == .orphaned, verified else { return }
                    verified = false
                }
                commit(action)
            }
        } message: { action in
            Text(verbatim: summary(action))
        }
    }

    @ViewBuilder private var location: some View {
        switch row.location {
        case .exact(let match): Text(verbatim: UI.line(match))
        case .candidate(let match):
            Text(UI.candidate).foregroundStyle(.secondary)
            Text(verbatim: UI.line(match))
        case .ambiguous: Text(UI.ambiguous)
        case .missing: Text(UI.missing)
        }
    }

    private var relocate: some View {
        VStack(alignment: .leading, spacing: MeetingUI.small) {
            Divider()
            Menu(UI.choose) {
                ForEach(row.choices) { choice in
                    Button { line = choice.id } label: { Text(verbatim: UI.line(choice)) }
                }
            }
            if let target {
                Text(verbatim: UI.line(target))
                Button(UI.relocate) { pending = .relocate(row.id, line: target.id) }
            }
        }
    }

    private var confirmation: String {
        switch pending {
        case .claim: UI.claim
        case .relocate: UI.relocate
        case .unlink: UI.unlink
        case .release: UI.release
        case nil: UI.title
        }
    }

    private func summary(_ action: Action) -> String {
        var lines = [UI.node(row)]
        switch action {
        case .claim: lines.append(UI.explanation(row))
        case .relocate(_, let line):
            lines.append(UI.relocateHint)
            if let choice = row.choices.first(where: { $0.id == line }) { lines.append(UI.line(choice)) }
        case .unlink: lines.append(UI.unlinkExplanation(row))
        case .release: lines.append(UI.releaseHint)
        }
        lines.append(UI.taskDetails(row))
        return lines.joined(separator: MeetingNotePolicy.paragraph)
    }
}

struct MeetingCheckboxConfirmation: View {
    typealias UI = MeetingReconciliationUI
    let line: Int
    let before: String
    let after: String
    let checkbox: UI.Checkbox
    var destination: Entry? = nil
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: MeetingUI.gap) {
            Text(verbatim: UI.previewTitle(line)).font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: MeetingUI.small) {
                    Text(verbatim: UI.actionState + UI.divider + checkbox.label)
                    if let syncText = checkbox.syncText {
                        Text(verbatim: syncText).font(.callout).foregroundStyle(.secondary)
                    }
                    Text(UI.singleLineHint).font(.callout)
                    if let destination {
                        MCPDestinationNotice(library: destination.library, folderID: destination.doc.folderID)
                    }
                    Divider()
                    Text(UI.before).font(.headline)
                    Text(verbatim: before).font(.body.monospaced())
                    Divider()
                    Text(UI.after).font(.headline)
                    Text(verbatim: after).font(.body.monospaced())
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Spacer()
                Button(MeetingSubmissionUI.cancel, role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                if let checked = checkbox.desiredChecked {
                    Button(checked ? UI.check : UI.uncheck, action: confirm)
                }
            }
        }
        .padding(MeetingUI.inset)
        .frame(minWidth: MeetingUI.minimumWidth, idealWidth: MeetingUI.width,
               minHeight: MeetingUI.minimumHeight, idealHeight: MeetingUI.height)
    }
}
