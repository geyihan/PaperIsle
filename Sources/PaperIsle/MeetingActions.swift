import SwiftUI
import IsleCore
import OSLog

enum MeetingActionPolicy {
    static let limit = OmniBatch.Policy.limit
    static let titleLimit = min(PlanPolicy.maxTitle, TaskLinkPolicy.maxTitle)
    static let invalid = Problem("行动项含已完成行最多 \(limit) 条，每条不超过 \(titleLimit) 字且不能含控制字符。请核对纪要。")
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

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.title.utf8.elementsEqual(rhs.title.utf8)
        }
    }
    let source: SOPSource
    let rows: [Action]

    static func parse(_ body: String) throws -> [Action] {
        // A checked occurrence can still make an unchecked title ambiguous.
        // Extraction and durable binding must admit exactly the same edition.
        try MeetingActionLocator.parse(body).compactMap { row in
            guard !row.checked, !row.anchor.duplicate else { return nil }
            return Action(id: row.id, title: row.title)
        }
    }

    @MainActor static func load(_ key: EntryKey, book: MeetingBook, meeting: Meeting, model: Workspace,
                                verify: @escaping @Sendable () throws -> Void) async throws -> Self {
        guard let note = book[meeting], note.key == key, note.draft == nil, model.files.home == book.home,
              let entry = model.materialEntry(key), CitationDocument(entry: entry).stable,
              model.markdownNotices[key.library] == nil else { throw MeetingActionPolicy.changed }
        let source = try SOPSource(entry)
        try source.check(model)
        let access = MaterialReviewStamp(model, customer: nil), files = model.files
        let worker = Task.detached(priority: .userInitiated) {
            try access.checkAccess(files)
            try verify()
            try book.check()
            try access.checkAccess(files)
            try source.verifyDisk(home: book.home)
            let result = try Self.parse(source.body)
            try access.checkAccess(files)
            return result
        }
        let rows = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                         onCancel: { worker.cancel() })
        try Task.checkCancellation()
        try access.checkAccess(files)
        try book.check()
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
            MeetingReconciliationView(model: model, key: key, meeting: meeting, request: request, book: book)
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
        .onChange(of: model.materialEntry(key)?.library.revision) { _, _ in
            preview = nil
            selected = nil
            issue = nil
            loading = false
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
                try Task.checkCancellation()
                try request.check()
                preview = page
                selected = page.rows.first?.id
            } catch is CancellationError {
                return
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
    static let projectButton = "创建到所选项目"
    static let projectDetail = "发送所选任务的标题、项目名称与标识、父目录标识、修订时间和所选计划字段。纪要正文、定位和回链留在本机。"
    static let projectRejected = "未创建任务。请同步 OmniFocus，重新核对目标项目、标签和纪要。"
    static let invalidProject = "请核对项目、标签、日期和预计时长，重新确认后提交。"
    static let needsReview = Problem("行动项关联尚未核实。请先同步并核对记录，不要重复创建。")
    static let remoteFull = Problem("计入待同步和待核对的任务后，OmniFocus 同步缓存已达 \(PlanPolicy.maxRemote) 项上限。")
    static let unsynced = "尚无同步目录，缓存余量未知"
    static let unknown = "外部提交未确认，请在纪要的任务关联中核对后再操作。"
    static let success = "任务已创建并关联纪要。"
    static let remoteSuccess = "已收到创建回执。同步后在纪要中核对任务实例。"

    static func localSlots(_ capacity: MeetingCapacity) -> String {
        let available = "本机计划可用 \(capacity.local) 项"
        return capacity.reserved > .zero ? available + "，已为待同步或待核对的任务预留 \(capacity.reserved) 项" : available
    }

    static func remoteSlots(_ capacity: MeetingCapacity) -> String {
        let cache = capacity.remote.map { "同步缓存剩余 \($0) 项" } ?? unsynced
        return "本篇关联剩余 \(capacity.document) 条，本机全部关联剩余 \(capacity.links) 条。\(cache)"
    }

    static let visibleProblems = [
        duplicate, needsReview, MeetingActionLedgerPolicy.duplicate, MeetingActionLedgerPolicy.full,
        MeetingActionLedgerPolicy.unavailable, MeetingActionLedgerPolicy.stale, PlanWorkScope.outside, PlanWorkScope.unavailable, PlanArchivePolicy.full,
        TaskLinkArchivePolicy.full, TaskLinkArchivePolicy.documentFull, remoteFull,
        PlanArchivePolicy.unavailable, TaskLinkArchivePolicy.unavailable,
        OmniWritePolicy.pending, OmniWriteCheckpoint.Policy.concurrent, OmniWriteCheckpoint.Policy.unavailable
    ]
}

/// Immutable confirmation. Recheck source, selected event and plan after
/// each suspension. A remote task always uses the existing durable outbox.
struct MeetingSubmission {
    enum Destination { case local, omniFocus }
    let preview: MeetingActions
    let action: MeetingActions.Action
    let destination: Destination
    let version: UUID
    var permit: OmniAutomation.Permit? = nil
    var projectOptions: MeetingProjectOptions? = nil
    var projectSummary: String? = nil

    static func inboxDraft(_ action: MeetingActions.Action, entry: Entry) throws -> TaskDraft {
        try TaskLinkPolicy.validateTitle(action.title)
        var draft = TaskDraft(entry: entry, anchor: nil)
        draft.title = action.title
        _ = try draft.submission()
        return draft
    }

    @MainActor func submit(meeting: Meeting, book: MeetingBook, model: Workspace,
                           transfer: TaskTransfer? = nil,
                           checkGrant: @escaping @MainActor @Sendable () throws -> Void,
                           verify: @escaping @Sendable () throws -> Void) async throws {
        let originalPermit = permit ?? model.omniRefresh.permit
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
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        guard scope.allowsProject(projectOptions?.projectID) else { throw PlanWorkScope.outside }
        guard projectOptions == nil || (destination == .omniFocus && projectOptions?.projectID != nil)
        else { throw MeetingActionPolicy.changed }
        try Self.checkDuplicate(action.title, key: entry.id, plans: store)
        try MeetingCapacity(plans: store, key: entry.id).check(destination)
        switch destination {
        case .local:
            let item = PlanItem(title: action.title, key: entry.id, libraryName: entry.libraryName)
            try item.validate()
            let checkLinks = store.taskLinks.reviewRevisionCheck()
            let access = MaterialReviewStamp(model, customer: nil)
            let creation = try MeetingCreation.reserve(meeting: meeting, key: entry.id, body: preview.source.body,
                action: action, task: .local(id: item.id), projectID: nil, store: store, home: book.home)
            do {
                try store.save(item, replacing: nil, verifyBeforeCommit: {
                    try checkGrant()
                    try access.checkAccess(model.files)
                    try book.check()
                    try checkLinks()
                    try creation.check()
                    try preview.source.verifyDisk(home: book.home)
                })
            } catch {
                creation.cancelIfUnsent(store: store)
                throw error
            }
            do { try creation.commit(store: store) }
            catch { throw MeetingSubmissionUI.needsReview }
            MeetingPolicy.log.info("Created local action from verified meeting note")
        case .omniFocus:
            guard model.companionEnabled, !model.omniRefresh.requiresRefresh else { throw ExtensionPreferences.unavailable }
            let draft = try Self.inboxDraft(action, entry: entry)
            let projectChange = try projectOptions?.change(title: action.title, store: store)
            let lease = try MeetingDispatch.acquire(home: book.home)
            defer { withExtendedLifetime(lease) {} }
            let dispatch = try MeetingDispatch(source: preview.source, meeting: meeting, book: book,
                                               model: model, version: version, permit: originalPermit,
                                               lease: lease, checkGrant: checkGrant, verify: verify)
            let creation = try MeetingCreation.reserve(meeting: meeting, key: entry.id, body: preview.source.body,
                action: action, task: .remote(linkID: draft.route.id, remoteID: nil),
                projectID: projectOptions?.projectID, customerID: projectOptions?.customerID, store: store, home: book.home)
            try await OmniAutomation.checkingBeforeDispatch({ try creation.check() }) {
                try await (transfer ?? model.taskTransfer).submit(draft, checking: dispatch,
                    project: projectChange, creation: creation, onUnsent: { creation.cancelIfUnsent(store: store) })
            }
            store.reconcileTaskLinks()
            do { try creation.commit(store: store) }
            catch { throw MeetingSubmissionUI.needsReview }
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
    @UIState private var options = MeetingProjectOptions()
    @UIState private var pending: MeetingSubmission?
    @UIState private var sending = false
    @UIState private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MeetingUI.small) {
            if model.omniEnabled || options.customerID != nil || options.projectID != nil {
                MeetingProjectFields(model: model, options: $options)
            }
            MeetingCreationButtons(plans: model.plans, links: model.taskLinks, key: preview.source.key,
                                   omniEnabled: model.omniEnabled, inProject: options.projectID != nil,
                                   choosingCustomer: options.customerID != nil, prepare: prepare)
            MeetingAdoptionView(model: model, preview: preview, action: action, request: request,
                                meeting: meeting, book: book, customerID: options.customerID,
                                projectID: options.projectID)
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
                 (submission.projectSummary ?? (submission.destination == .local ? UI.localDetail : UI.remoteDetail)))
        }
    }

    private func prepare(_ destination: MeetingSubmission.Destination) {
        guard !sending else { return }
        result = nil
        guard options.customerID == nil || options.projectID != nil else {
            result = UI.invalidProject
            return
        }
        let project = destination == .omniFocus && options.projectID != nil ? options : nil
        var summary: String?
        if let project {
            do {
                guard let catalog = model.plans.catalog else { throw MeetingActionPolicy.changed }
                _ = try project.change(title: action.title, store: model.plans)
                summary = try project.summary(catalog: catalog) + MeetingNotePolicy.paragraph + UI.projectDetail
            } catch {
                result = UI.invalidProject
                return
            }
        }
        pending = MeetingSubmission(preview: preview, action: action, destination: destination,
                                    version: model.plans.generation,
                                    permit: destination == .omniFocus ? model.omniRefresh.permit : nil,
                                    projectOptions: project, projectSummary: summary)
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
                result = submission.destination == .local ? UI.success : UI.remoteSuccess
            } catch {
                MeetingPolicy.log.warning("Stopped action submission or retained pending receipt")
                let message = (error as? Problem)?.message
                if UI.visibleProblems.contains(where: { $0.message == message }) {
                    result = message
                } else {
                    let pending = model.taskLinks.items.contains {
                        $0.key == preview.source.key && $0.remoteID == nil &&
                        Organization.key($0.title) == Organization.key(action.title)
                    }
                    if pending { result = UI.unknown }
                    else if error is TaskNotCreated, submission.projectOptions != nil { result = UI.projectRejected }
                    else { result = MeetingActionPolicy.changed.message }
                }
            }
        }
    }
}

private struct MeetingCreationButtons: View {
    typealias UI = MeetingSubmissionUI
    @ObservedObject var plans: PlanStore
    @ObservedObject var links: TaskLinkStore
    let key: EntryKey
    let omniEnabled: Bool
    let inProject: Bool
    let choosingCustomer: Bool
    let prepare: (MeetingSubmission.Destination) -> Void

    var body: some View {
        let capacity = MeetingCapacity(plans: plans, key: key)
        let local = capacity.problem(for: .local)
        let remote = capacity.problem(for: .omniFocus)
        VStack(alignment: .leading, spacing: MeetingUI.small) {
            if let issue = capacity.issue {
                Text(verbatim: issue.message).foregroundStyle(.red)
            } else {
                Text(verbatim: UI.localSlots(capacity)).font(.callout).foregroundStyle(.secondary)
                if omniEnabled {
                    Text(verbatim: UI.remoteSlots(capacity)).font(.callout).foregroundStyle(.secondary)
                }
                if let problem = local ?? (omniEnabled ? remote : nil) {
                    Text(verbatim: problem.message).foregroundStyle(.red)
                }
            }
            if !choosingCustomer && !inProject { Button(UI.local) { prepare(.local) }.disabled(local != nil) }
            if omniEnabled && (inProject || !choosingCustomer) {
                Button(inProject ? UI.projectButton : UI.remote) { prepare(.omniFocus) }.disabled(remote != nil)
            }
        }
    }
}
