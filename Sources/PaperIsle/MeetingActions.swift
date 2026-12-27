import SwiftUI
import IsleCore
import OSLog

enum MeetingActionPolicy {
    static let limit = OmniBatch.Policy.limit
    static let titleLimit = min(PlanPolicy.maxTitle, TaskLinkPolicy.maxTitle)
    static let invalid = Problem("行动项过多、过长或含控制字符，请在纪要中核对后重试。")
    static let changed = Problem("会议、纪要或编辑状态已变，请先保存并重新提取。")
    static let extract = "提取行动项", select = "选择行动项"
    static let empty = "没有待处理的行动项。请在纪要的「行动项」标题下添加未勾选的 Markdown 待办。"
    static let hint = "只读取本篇纪要的行动项。已完成、示例代码和重复标题会跳过。"
    static let line = "行"
}

struct MeetingActions: Sendable {
    struct Action: Identifiable, Equatable, Sendable {
        let id: Int
        let title: String
    }
    let source: SOPSource
    let rows: [Action]

    static func parse(_ body: String) throws -> [Action] {
        typealias Rule = MeetingActionPolicy
        var seen = Set<String>(), result = [Action]()
        for item in try ChecklistParser.tasks(in: body)
        where !item.checked && item.heading == MeetingNotePolicy.actionHeading {
            try Task.checkCancellation()
            guard item.text.count <= Rule.titleLimit, item.text.utf8.count <= Rule.titleLimit * MemoryLayout<Unicode.Scalar>.size,
                  item.text.rangeOfCharacter(from: .controlCharacters) == nil else { throw Rule.invalid }
            guard seen.insert(Organization.key(item.text)).inserted else { continue }
            guard result.count < Rule.limit else { throw Rule.invalid }
            result.append(Action(id: item.lineNumber, title: item.text))
        }
        return result
    }

    @MainActor static func load(_ key: EntryKey, book: MeetingBook, meeting: Meeting, model: Workspace,
                                verify: @escaping @Sendable () throws -> Void) async throws -> Self {
        guard let note = book[meeting], note.key == key, note.draft == nil, model.files.home == book.home,
              let entry = model.materialEntry(key), CitationDocument(entry: entry).stable,
              model.markdownNotices[key.library] == nil else { throw MeetingActionPolicy.changed }
        let source = try SOPSource(entry)
        try source.check(model)
        let worker = Task.detached(priority: .userInitiated) {
            try verify()
            try book.check()
            try source.verifyDisk(home: book.home)
            return try Self.parse(source.body)
        }
        let rows = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                         onCancel: { worker.cancel() })
        try Task.checkCancellation()
        try source.check(model)
        guard model.markdownNotices[key.library] == nil else { throw MeetingActionPolicy.changed }
        return Self(source: source, rows: rows)
    }
}

struct MeetingActionPane: View {
    typealias UI = MeetingActionPolicy
    @ObservedObject var model: Workspace
    let meeting: Meeting
    let request: MeetingRequest
    let book: MeetingBook
    let key: EntryKey
    @UIState private var preview: MeetingActions?
    @UIState private var selected: Int?
    @UIState private var issue: String?
    @UIState private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: MeetingUI.small) {
            Text(UI.hint).foregroundStyle(.secondary).font(.callout)
            Button(UI.extract) { loading = true }.disabled(loading)
            if loading { ProgressView() }
            if let preview {
                if preview.rows.isEmpty { Text(UI.empty) }
                else {
                    Picker(UI.select, selection: $selected) {
                        ForEach(preview.rows) { row in
                            Text(verbatim: String(row.id) + UI.line + " · " + row.title).tag(Optional(row.id))
                        }
                    }
                    if let action = preview.rows.first(where: { $0.id == selected }) {
                        Text(verbatim: action.title).textSelection(.enabled)
                        MeetingSubmissionView(model: model, preview: preview, action: action,
                                              request: request, meeting: meeting, book: book)
                            .id(action.id)
                    }
                }
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.red) }
        }
        .task(id: loading) {
            guard loading else { return }
            defer { loading = false }
            preview = nil
            issue = nil
            let request = request, meeting = meeting
            do {
                let page = try await MeetingActions.load(key, book: book, meeting: meeting, model: model) {
                    guard try request.read().contains(meeting) else { throw UI.changed }
                }
                try request.check()
                preview = page
                selected = page.rows.first?.id
            } catch {
                MeetingPolicy.log.warning("Meeting action preview rejected")
                issue = (error as? Problem)?.message == UI.invalid.message ? UI.invalid.message : UI.changed.message
            }
        }
    }
}

enum MeetingSubmissionUI {
    static let local = "加入本机计划", remote = "创建到 OmniFocus 收件箱"
    static let confirm = "确认创建任务", cancel = "取消", commit = "确认创建"
    static let localDetail = "创建一条未排期任务，关联当前纪要。"
    static let remoteDetail = "发送所选任务标题、知识库名、纪要标题及纸屿回链。不会发送正文或其他行动项。"
    static let duplicate = Problem("这篇纪要已有同名任务或待核对的提交，未重复创建。")
    static let unknown = "外部提交未确认，请在纪要的任务关联中核对后再操作。"
    static let success = "任务已创建并关联纪要。"
}

/// Immutable confirmation. Recheck source, selected event and plan after
/// each suspension. A remote task always uses the existing durable outbox.
struct MeetingSubmission {
    enum Destination { case local, omniFocus }
    let preview: MeetingActions
    let action: MeetingActions.Action
    let destination: Destination
    let version: UUID

    static func inboxDraft(_ action: MeetingActions.Action, entry: Entry) throws -> TaskDraft {
        try TaskLinkPolicy.validateTitle(action.title)
        var draft = TaskDraft(entry: entry, anchor: nil)
        draft.title = action.title
        _ = try draft.submission()
        return draft
    }

    @MainActor func submit(meeting: Meeting, book: MeetingBook, model: Workspace,
                           checkGrant: @MainActor () throws -> Void,
                           verify: @escaping @Sendable () throws -> Void) async throws {
        let current = try await MeetingActions.load(preview.source.key, book: book, meeting: meeting,
                                                    model: model, verify: verify)
        try Task.checkCancellation()
        try checkGrant()
        try preview.source.check(model)
        guard current.rows.contains(action), preview.rows.contains(action),
              let entry = model.materialEntry(preview.source.key), !model.inProgress,
              !model.taskTransfer.busy, !model.omniWrites.busy else { throw MeetingActionPolicy.changed }
        let store = model.plans
        try store.checkRevision(version)
        let scope = try store.preferences.workScope.resolve(catalog: model.omniEnabled ? store.catalog : nil)
        guard scope.allowsProject(nil) else { throw PlanWorkScope.outside }
        try Self.checkDuplicate(action.title, key: entry.id, plans: store)
        switch destination {
        case .local:
            let item = PlanItem(title: action.title, key: entry.id, libraryName: entry.libraryName)
            try item.validate()
            try store.save(item, replacing: nil)
            MeetingPolicy.log.info("Created local action from verified meeting note")
        case .omniFocus:
            guard model.omniEnabled, !model.omniRefresh.requiresRefresh else { throw ExtensionPreferences.unavailable }
            let draft = try Self.inboxDraft(action, entry: entry)
            try await model.taskTransfer.submit(draft)
            store.reconcileTaskLinks()
        }
    }

    @MainActor static func checkDuplicate(_ title: String, key: EntryKey, plans: PlanStore) throws {
        try plans.taskLinks.checkRevision()
        let value = Organization.key(title)
        guard !plans.items.contains(where: { $0.key == key && Organization.key($0.title) == value }),
              !plans.taskLinks.items.contains(where: { $0.key == key && Organization.key($0.title) == value })
        else { throw MeetingSubmissionUI.duplicate }
    }
}

struct MeetingSubmissionView: View {
    typealias UI = MeetingSubmissionUI
    @ObservedObject var model: Workspace
    let preview: MeetingActions
    let action: MeetingActions.Action
    let request: MeetingRequest
    let meeting: Meeting
    let book: MeetingBook
    @UIState private var pending: MeetingSubmission?
    @UIState private var sending = false
    @UIState private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MeetingUI.small) {
            Button(UI.local) { prepare(.local) }
            if model.omniEnabled { Button(UI.remote) { prepare(.omniFocus) } }
            if sending { ProgressView() }
            if let result { Text(verbatim: result).font(.callout) }
        }
        .disabled(sending)
        .interactiveDismissDisabled(sending)
        .alert(UI.confirm, isPresented: Binding(get: { pending != nil },
            set: { if !$0 { pending = nil } }), presenting: pending) { submission in
            Button(UI.cancel, role: .cancel) {}
            Button(UI.commit) { send(submission) }
        } message: { submission in
            Text(verbatim: submission.action.title + MeetingNotePolicy.paragraph +
                 (submission.destination == .local ? UI.localDetail : UI.remoteDetail))
        }
    }

    private func prepare(_ destination: MeetingSubmission.Destination) {
        guard !sending else { return }
        pending = MeetingSubmission(preview: preview, action: action, destination: destination,
                                    version: model.plans.generation)
    }

    private func send(_ submission: MeetingSubmission) {
        guard !sending else { return }
        sending = true
        result = nil
        let request = request, meeting = meeting
        Task {
            defer { sending = false }
            do {
                try await submission.submit(meeting: meeting, book: book, model: model,
                                            checkGrant: { try request.check() }) {
                    guard try request.read().contains(meeting) else { throw MeetingActionPolicy.changed }
                }
                result = UI.success
            } catch {
                MeetingPolicy.log.warning("Stopped action submission or retained pending receipt")
                let message = (error as? Problem)?.message
                if message == UI.duplicate.message || message == PlanWorkScope.outside.message {
                    result = message
                } else {
                    let pending = model.taskLinks.items.contains {
                        $0.key == preview.source.key && $0.remoteID == nil &&
                        Organization.key($0.title) == Organization.key(action.title)
                    }
                    result = pending ? UI.unknown : MeetingActionPolicy.changed.message
                }
            }
        }
    }
}
