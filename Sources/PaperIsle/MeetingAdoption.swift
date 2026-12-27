import SwiftUI
import IsleCore
import OSLog

/// Titles can veto an unresolved submission. They never select a task.
private struct MeetingClaims {
    private typealias Rule = MeetingActionLedgerPolicy
    private let key: EntryKey
    private let pending: Set<String>
    private var receipts = [String: TaskLink]()
    private var usedLinks = Set<UUID>()
    private var usedRemote = Set<String>()
    private var usedInstances = Set<UUID>()

    init(key: EntryKey, occurrence: String, title: String,
         ledger: MeetingActionLedger, links: [TaskLink]) throws {
        guard ledger.rows.count < Rule.maxEntries else { throw Rule.full }
        guard links.count <= TaskLinkArchivePolicy.maxItems else { throw TaskLinkArchivePolicy.unavailable }
        self.key = key
        pending = Set(links.lazy.filter { $0.key == key && $0.remoteID == nil }.map { Organization.key($0.title) })
        guard !pending.contains(Organization.key(title)) else { throw TaskLinkArchivePolicy.pending }
        for link in links {
            if let remote = link.remoteID {
                guard receipts.updateValue(link, forKey: remote) == nil else { throw TaskLinkArchivePolicy.duplicateID }
            }
        }
        for row in ledger.rows {
            try Task.checkCancellation()
            guard (row.key == key) == (row.occurrence == occurrence) else { throw Rule.stale }
            if let instance = row.reviewIdentity { usedInstances.insert(instance) }
            switch row.task {
            case .local(let id): usedInstances.insert(id)
            case .remote(let link, let remote):
                usedLinks.insert(link)
                if let remote { usedRemote.insert(remote) }
            }
        }
    }

    func permits(_ item: PlanItem, lastSync: Date?, catalog: OmniCatalog?) -> Bool {
        guard item.anchor == nil, item.status != .cancelled, !usedInstances.contains(item.reviewIdentity),
              pending.isEmpty || !pending.contains(Organization.key(ExistingTaskLink.fallbackTitle(item.title)))
        else { return false }
        switch item.origin {
        case .markdown: return false
        case .local: return item.key == key
        case .omniFocus:
            guard let lastSync, let remote = item.remoteID, catalog?.completionStates?[remote] != nil,
                  ExistingTaskLink.canAttach(item),
                  !usedRemote.contains(remote) else { return false }
            guard let link = receipts[remote] else { return item.key == nil && !item.documentKeys.contains(key) }
            guard let observed = link.observedAt, lastSync >= observed else { return false }
            return !usedLinks.contains(link.id) && link.key == key && item.key == key && link.anchor == nil
        }
    }
}

/// A single user choice from one plan, directory and receipt revision.
struct MeetingAdoption: Sendable {
    private typealias Rule = MeetingActionLedgerPolicy
    static let partial = Problem("已保存任务与纪要的关联，行动项尚未绑定。请核对本篇已关联的任务，再次认领。")
    let id = UUID()
    let items: [PlanItem]
    let scope: MeetingTaskScope
    let projects: [PlanFacet]
    private let source: SOPSource
    private let action: MeetingActions.Action
    private let anchor: MeetingActionAnchor
    private let meeting: Meeting
    private let book: MeetingBook
    private let ledger: MeetingActionLedger
    private let stamp: MaterialReviewStamp
    private let permit: OmniAutomation.Permit
    private let linksDigest: Data

    @MainActor static func load(preview: MeetingActions, action: MeetingActions.Action,
                                meeting: Meeting, book: MeetingBook, model: Workspace,
                                customerID: String? = nil, projectID: String? = nil) async throws -> Self {
        let source = preview.source, key = source.key, store = model.plans
        guard book.home == model.files.home, book.home == store.reportHome,
              let note = book[meeting], note.key == key, note.draft == nil,
              customerID.map(SOPRun.validID) ?? true, projectID.map(SOPRun.validID) ?? true,
              preview.rows.contains(action), model.markdownNotices[key.library] == nil else {
            throw MeetingActionPolicy.changed
        }
        try source.check(model)
        let stamp = MaterialReviewStamp(model, customer: nil), permit = model.omniRefresh.permit
        guard stamp.ready, !model.taskTransfer.busy else { throw ExistingTaskLink.busy }
        let work = store.preferences.workScope, catalog = stamp.enabled ? store.catalog : nil
        let tasks = store.items, sync = store.lastSync, links = store.taskLinks.items
        let checkPlan = store.reviewRevisionCheck(), checkLinks = store.taskLinks.reviewRevisionCheck()
        let digest = store.taskLinks.reportDigest, files = model.files
        let result = try await MaterialReviewPage.background {
            try stamp.checkAccess(files)
            try checkPlan()
            try checkLinks()
            try book.check()
            try source.verifyDisk(home: book.home)
            let ledger = try MeetingActionLedger(home: book.home)
            let anchor = try MeetingCreation.availableAnchor(action, body: source.body, key: key, ledger: ledger)
            guard tasks.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
            try catalog?.validate(items: tasks)
            let scope = try MeetingTaskScope(catalog: catalog, work: work, customerID: customerID)
            if let projectID, !scope.projectIDs.contains(projectID) { throw PlanWorkScope.outside }
            let projects = scope.directory?.projects.filter { scope.projectIDs.contains($0.id) } ?? []
            let claims = try MeetingClaims(key: key, occurrence: meeting.id, title: action.title,
                                           ledger: ledger, links: links)
            var ids = Set<UUID>(), instances = Set<UUID>()
            let items = try tasks.filter { item in
                try Task.checkCancellation()
                guard ids.insert(item.id).inserted, instances.insert(item.reviewIdentity).inserted
                else { throw PlanArchivePolicy.invalidSync }
                guard projectID == nil || projectID == item.project?.id, scope.includes(item),
                      claims.permits(item, lastSync: sync, catalog: catalog) else { return false }
                try item.validate()
                return true
            }
            return Self(items: items, scope: scope, projects: projects, source: source, action: action,
                        anchor: anchor, meeting: meeting, book: book, ledger: ledger,
                        stamp: stamp, permit: permit, linksDigest: digest)
        }
        try result.checkWindow(model, expected: stamp, digest: digest)
        MeetingPolicy.log.debug("Prepared meeting adoption choices, count \(result.items.count, privacy: .public)")
        return result
    }

    @MainActor private func checkWindow(_ model: Workspace, expected: MaterialReviewStamp, digest: Data) throws {
        try Task.checkCancellation()
        guard model.files.home == book.home, expected.ready, expected.enabled == stamp.enabled,
              expected == MaterialReviewStamp(model, customer: nil), !model.taskTransfer.busy,
              !stamp.enabled || (permit.current && model.omniRefresh.permit.identity == permit.identity),
              model.taskLinks.issue == nil, model.taskLinks.reportDigest == digest,
              model.markdownNotices[source.key.library] == nil else { throw Rule.stale }
        try source.check(model)
    }

    @MainActor func adopt(_ selected: PlanItem, model: Workspace,
                          checkGrant: @escaping @MainActor @Sendable () throws -> Void,
                          verify: @escaping @Sendable () throws -> Void) async throws -> MeetingActionBinding {
        guard let item = items.first(where: { $0.id == selected.id }), item == selected,
              item.title.utf8.elementsEqual(selected.title.utf8) else { throw Rule.stale }
        try checkWindow(model, expected: stamp, digest: linksDigest)
        let current = try await MeetingActions.load(source.key, book: book, meeting: meeting, model: model, verify: verify)
        guard current.rows.contains(action), let entry = model.materialEntry(source.key) else {
            throw MeetingActionPolicy.changed
        }
        let store = model.plans
        try checkGrant()
        try checkWindow(model, expected: stamp, digest: linksDigest)
        let project = item.project?.id, path = try scope.folderPath(for: item.project?.id)
        guard project.map(SOPRun.validID) ?? true, path?.allSatisfy(SOPRun.validID) ?? true
        else { throw Rule.stale }
        let lease = item.origin == .omniFocus ? try MeetingDispatch.acquire(home: book.home) : nil
        defer { withExtendedLifetime(lease) {} }
        var linked = item
        if item.key == nil {
            guard item.origin == .omniFocus else { throw Rule.stale }
            linked = try model.attachExistingTask(item, to: entry, version: stamp.version) {
                try checkGrant()
                guard try lease?.pending() == nil else { throw OmniWritePolicy.pending }
                try checkWindow(model, expected: stamp, digest: linksDigest)
                try ledger.check()
                try stamp.checkAccess(model.files)
                try book.check()
                try source.verifyDisk(home: book.home)
            }
        }

        // Only a new document link advances the in-memory plan revision.
        // Never undo that receipt if the independent ledger commit fails.
        do {
            let expected = item.key == nil ? MaterialReviewStamp(model, customer: nil) : stamp
            let digest = item.key == nil ? store.taskLinks.reportDigest : linksDigest
            guard linked.key == source.key, linked.id == item.id, linked.reviewIdentity == item.reviewIdentity,
                  linked.project?.id == project, linked.remoteID == item.remoteID, store.items.contains(linked)
            else { throw Rule.stale }
            let task: MeetingActionTask
            if let remote = linked.remoteID {
                guard let link = store.taskLinks.items.first(where: { $0.remoteID == remote }),
                      link.key == source.key, link.anchor == linked.anchor else { throw Rule.stale }
                task = .remote(linkID: link.id, remoteID: remote)
            } else {
                guard linked.origin == .local else { throw Rule.stale }
                task = .local(id: linked.id)
            }
            let binding = MeetingActionBinding(occurrence: meeting.id, key: source.key, anchor: anchor,
                task: task, projectID: project, folderPath: path, reviewIdentity: linked.reviewIdentity,
                customerID: scope.customerID, state: .bound)
            _ = try ledger.insert(binding) {
                try checkGrant()
                guard try lease?.pending() == nil else { throw OmniWritePolicy.pending }
                try checkWindow(model, expected: expected, digest: digest)
                try expected.checkAccess(model.files)
                try book.check()
                try source.verifyDisk(home: book.home)
                try store.checkRevision(expected.version)
                try store.taskLinks.checkRevision()
            }
            MeetingPolicy.log.info("Adopted one meeting action using an existing task")
            return binding
        } catch {
            guard item.key == nil else { throw error }
            MeetingPolicy.log.warning("Retained document association after interrupted meeting action adoption")
            throw Self.partial
        }
    }
}

private enum MeetingAdoptionUI {
    static let open = "认领已有任务…", title = "认领已有任务"
    static let confirm = "确认关联行动项", commit = "确认关联"
    static let all = "全部客户", customer = "客户文件夹"
    static let instruction = "仅在本机保存关联，不创建任务，不修改纪要或 OmniFocus。"
    static let attach = "同时将所选任务关联到本篇纪要。"
    static let success = "行动项已关联所选任务。"
    static let visible = MeetingSubmissionUI.visibleProblems + [
        MeetingAdoption.partial, TaskLinkArchivePolicy.pending, ExistingTaskLink.busy, OmniFolderIndex.unavailable
    ]

    static func message(_ error: Error) -> String {
        let message = (error as? Problem)?.message
        return visible.first { $0.message == message }?.message ?? MeetingActionPolicy.changed.message
    }

    static func original(_ action: MeetingActions.Action) -> String {
        String(action.id) + MeetingActionPolicy.line + OmniSyncUI.separator + action.title
    }

    static func detail(_ item: PlanItem, in scope: MeetingTaskScope, action: MeetingActions.Action) -> String {
        var lines = [original(action), item.origin.label + OmniSyncUI.separator + item.title]
        if let customer = scope.customerID.flatMap({ scope.directory?.folderNames[$0] }) { lines.append(customer) }
        if let project = item.project.flatMap({ scope.directory?.projectNames[$0.id] }) { lines.append(project) }
        else { lines.append(item.origin == .local ? PlanGroup.project.unassigned : OmniSyncUI.inbox) }
        lines.append(item.remoteID ?? item.id.uuidString)
        if item.key == nil { lines.append(attach) }
        lines.append(instruction)
        return lines.joined(separator: OmniSyncUI.line)
    }
}

struct MeetingAdoptionView: View {
    @ObservedObject var model: Workspace
    let preview: MeetingActions
    let action: MeetingActions.Action
    let request: MeetingRequest
    let meeting: Meeting
    let book: MeetingBook
    var customerID: String? = nil
    var projectID: String? = nil
    @UIState private var presenting = false
    @UIState private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MeetingUI.small) {
            Button(MeetingAdoptionUI.open) { result = nil; presenting = true }
            if let result { Text(verbatim: result).font(.callout) }
        }
        .sheet(isPresented: $presenting) {
            MeetingAdoptionSheet(model: model, plans: model.plans, links: model.taskLinks,
                preview: preview, action: action, request: request, meeting: meeting, book: book,
                customerID: customerID, projectID: projectID) { result = $0 }
        }
    }
}

private struct MeetingAdoptionSheet: View {
    private typealias UI = MeetingAdoptionUI
    private struct Filter: Equatable {
        let customer: String?
        let project: String?
        let version: UUID
        let links: Data
        let permit: UUID
        let enabled: Bool
    }
    private struct Choice {
        let snapshot: MeetingAdoption
        let item: PlanItem
    }

    @ObservedObject var model: Workspace
    @ObservedObject var plans: PlanStore
    @ObservedObject var links: TaskLinkStore
    let preview: MeetingActions
    let action: MeetingActions.Action
    let request: MeetingRequest
    let meeting: Meeting
    let book: MeetingBook
    let customerID: String?
    let projectID: String?
    let finish: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var customer: String?
    @UIState private var project: String?
    @UIState private var rendered: Filter?
    @UIState private var snapshot: MeetingAdoption?
    @UIState private var pending: Choice?
    @UIState private var sending: Choice?
    @UIState private var issue: String?

    private var filter: Filter {
        Filter(customer: customerID ?? customer, project: projectID ?? project, version: plans.generation,
               links: links.reportDigest, permit: model.omniRefresh.permit.identity, enabled: model.companionEnabled)
    }

    var body: some View {
        let input = filter
        VStack(alignment: .leading, spacing: MeetingUI.gap) {
            Text(UI.title).font(.title2.bold())
            Text(verbatim: UI.original(action)).lineLimit(OmniSyncUI.lines).help(action.title)
            Text(UI.instruction).font(.callout).foregroundStyle(.secondary)
            Group {
                if let issue { Text(verbatim: issue).foregroundStyle(.red) }
                else if rendered == input, let snapshot, sending == nil {
                    VStack(spacing: MeetingUI.gap) {
                        if let directory = snapshot.scope.directory {
                            filters(input, directory: directory, projects: snapshot.projects)
                        }
                        MeetingAdoptionSelector(items: snapshot.items) { item in
                            guard input == filter, self.snapshot?.id == snapshot.id else { return }
                            pending = Choice(snapshot: snapshot, item: item)
                        }.id(snapshot.id)
                    }
                } else { ProgressView(MeetingUI.loading) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Spacer()
                Button(MeetingSubmissionUI.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(MeetingUI.inset)
        .frame(minWidth: MeetingUI.minimumWidth, idealWidth: MeetingUI.width,
               minHeight: MeetingUI.minimumHeight, idealHeight: MeetingUI.height)
        .disabled(sending != nil)
        .interactiveDismissDisabled(sending != nil)
        .task(id: input) { await load(input) }
        .task(id: sending?.snapshot.id) { if let sending { await commit(sending) } }
        .alert(UI.confirm, isPresented: Binding(get: { pending != nil },
                set: { if !$0 { pending = nil } }), presenting: pending) { choice in
            Button(MeetingSubmissionUI.cancel, role: .cancel) {}
            Button(UI.commit) {
                guard rendered == filter, sending == nil, snapshot?.id == choice.snapshot.id else { return }
                sending = choice
            }
        } message: { choice in
            Text(verbatim: UI.detail(choice.item, in: choice.snapshot.scope, action: action))
        }
    }

    private func filters(_ input: Filter, directory: OmniFolderIndex, projects: [PlanFacet]) -> some View {
        HStack(spacing: MeetingUI.small) {
            CustomerPicker(name: UI.customer, empty: UI.all, choices: directory.folders,
                           labels: directory.folderNames, selection: Binding(get: { input.customer },
                               set: { customer = $0; project = nil }))
                .disabled(customerID != nil || projectID != nil)
            CustomerPicker(name: PlanGroup.project.label, empty: CustomerUI.all, choices: projects,
                           labels: directory.projectNames, selection: Binding(get: { input.project },
                               set: { project = $0 }))
                .disabled(projectID != nil)
        }
    }

    private func load(_ input: Filter) async {
        guard sending == nil else { return }
        pending = nil
        issue = nil
        snapshot = nil
        do {
            try request.check()
            let page = try await MeetingAdoption.load(preview: preview, action: action, meeting: meeting, book: book,
                model: model, customerID: input.customer, projectID: input.project)
            try request.check()
            guard !Task.isCancelled, input == filter else { return }
            snapshot = page
            rendered = input
        } catch {
            guard !Task.isCancelled, input == filter else { return }
            MeetingPolicy.log.warning("Stopped meeting adoption preview")
            issue = UI.message(error)
        }
    }

    private func commit(_ choice: Choice) async {
        let request = request, meeting = meeting
        do {
            _ = try await choice.snapshot.adopt(choice.item, model: model, checkGrant: { try request.check() }) {
                guard try request.read().contains(meeting) else { throw MeetingActionPolicy.changed }
            }
            finish(UI.success)
        } catch {
            MeetingPolicy.log.warning("Stopped meeting adoption confirmation")
            finish(UI.message(error))
        }
        dismiss()
    }
}

private struct MeetingAdoptionSelector: View {
    private enum UI {
        static let search = "搜索任务名称、项目路径或任务 ID", field = "任务搜索词"
        static let existing = "已关联本篇", attach = "将关联本篇", select = "选择", more = "显示更多"
        static let empty = "当前范围内没有可认领的任务。"

        static func project(_ item: PlanItem) -> String {
            item.project?.fullName ?? (item.origin == .local ? PlanGroup.project.unassigned : OmniSyncUI.inbox)
        }

        static func identifier(_ item: PlanItem) -> String { item.remoteID ?? item.id.uuidString }
    }

    let items: [PlanItem]
    let select: (PlanItem) -> Void
    @UIState private var query = ""
    @UIState private var rendered: String?
    @UIState private var matches = [PlanItem]()
    @UIState private var limit = QuickOpenPolicy.rowLimit
    @UIState private var issue: String?

    var body: some View {
        let input = query
        VStack(spacing: MeetingUI.small) {
            HStack(spacing: MeetingUI.small) {
                TextField(UI.search, text: $query).accessibilityLabel(UI.search)
                if !query.isEmpty { IconButton(OmniSyncUI.clearIcon, OmniSyncUI.clear) { query = "" } }
                if rendered == input, issue == nil {
                    Text(OmniSyncUI.found(matches.count)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Group {
                if rendered != input {
                    ProgressView().controlSize(.small)
                } else if let issue {
                    Text(verbatim: issue).foregroundStyle(.red)
                } else if matches.isEmpty {
                    Text(items.isEmpty ? UI.empty : OmniSyncUI.noMatch).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(spacing: MeetingUI.small) {
                            ForEach(matches.prefix(limit)) { item in
                                row(item, input: input)
                                Divider()
                            }
                            if matches.count > limit { Button(UI.more) { limit += QuickOpenPolicy.rowLimit } }
                        }
                    }.id(input)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.task(id: input) { await search(input) }
    }

    private func row(_ item: PlanItem, input: String) -> some View {
        let context = [item.origin.label, item.status.label, item.key == nil ? UI.attach : UI.existing,
                       UI.project(item)].joined(separator: OmniSyncUI.separator)
        let identifier = UI.identifier(item)
        let detail = [item.title, context, identifier].joined(separator: OmniSyncUI.line)
        return HStack(spacing: MeetingUI.gap) {
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                Text(verbatim: item.title).fontWeight(.medium)
                Text(verbatim: context).font(.callout).foregroundStyle(.secondary)
                Text(verbatim: identifier).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            .lineLimit(OmniSyncUI.singleLine).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading).help(detail)
            Button(UI.select) {
                guard query == input, rendered == input, issue == nil else { return }
                select(item)
            }.fixedSize().accessibilityHint(detail)
        }
    }

    private func search(_ input: String) async {
        do {
            try PlanPolicy.checkInput(input, UI.field, limit: PlannerLayout.filterLimit)
            let term = input.clean, source = items
            if !term.isEmpty { try await Task.sleep(for: QuickOpenPolicy.delay) }
            let worker = Task.detached(priority: .userInitiated) {
                guard !term.isEmpty else { return source }
                return try source.filter { item in
                    try Task.checkCancellation()
                    return item.title.localizedCaseInsensitiveContains(term)
                        || UI.project(item).localizedCaseInsensitiveContains(term)
                        || UI.identifier(item).localizedCaseInsensitiveContains(term)
                }
            }
            let results = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                onCancel: { worker.cancel() })
            guard !Task.isCancelled, query == input else { return }
            matches = results
            issue = nil
            MeetingPolicy.log.debug("Meeting adoption search returned \(results.count, privacy: .public) candidates")
        } catch {
            guard !Task.isCancelled, query == input else { return }
            matches = []
            issue = (error as? Problem)?.message ?? MeetingActionPolicy.changed.message
            MeetingPolicy.log.warning("Rejected meeting adoption search")
        }
        limit = QuickOpenPolicy.rowLimit
        rendered = input
    }
}
