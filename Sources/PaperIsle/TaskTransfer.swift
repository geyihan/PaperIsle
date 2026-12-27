import Combine
import Foundation
import IsleCore
import OSLog

/// Reservation is durable before the external call. A crash or ambiguous reply
/// leaves a recoverable record. Only a proven pre-write rejection rolls it back.
@MainActor
final class TaskTransfer: ObservableObject {
    private let store: TaskLinkStore
    private let destination: any TaskDestination
    private let catalog: @MainActor () -> OmniCatalog?
    private let canAccess: @MainActor () -> Bool
    private let authorization: @MainActor () -> OmniAutomation.Permit
    @Published private(set) var busy = false
    var editing = false

    init(store: TaskLinkStore, destination: any TaskDestination,
         catalog: @escaping @MainActor () -> OmniCatalog? = { nil },
         authorization: @escaping @MainActor () -> OmniAutomation.Permit = { .init() },
         canAccess: @escaping @MainActor () -> Bool) {
        self.authorization = authorization
        self.catalog = catalog
        self.canAccess = canAccess
        self.store = store
        self.destination = destination
    }

    private func begin() throws {
        guard canAccess() else { throw ExtensionPreferences.unavailable }
        guard !busy else { throw Problem("正在等待任务结果，请稍后再操作。") }
        if let message = store.issue { throw Problem(message) }
        try Task.checkCancellation()
        busy = true
    }

    func submit(_ draft: TaskDraft) async throws {
        try await submit(draft, checking: nil)
    }

    func submit(_ draft: TaskDraft, checking meeting: MeetingDispatch?,
                project: OmniTaskChange? = nil, creation: MeetingCreation? = nil,
                onUnsent: () -> Void = {}) async throws {
        var definitelyUnsent = true
        defer { if definitelyUnsent { onUnsent() } }
        try begin()
        defer { busy = false }
        let request = try draft.submission()
        let route = draft.route
        // MeetingSubmission already owns this lease for the entire ledger
        // operation. Ordinary document sends acquire it before reserving.
        let lease = meeting == nil ? try store.beginDispatch() : nil
        defer { withExtendedLifetime(lease) {} }
        guard let checkLease = meeting?.checkLease ?? lease?.checkBeforeDispatch(nil) else {
            throw OmniWriteCheckpoint.Policy.unavailable
        }
        let reservation = try store.reserve(id: route.id, key: route.key, anchor: draft.anchor, title: request.title) {
            try meeting?.checkBeforeReservation(in: store)
            try creation?.check()
        }
        // Capture the version containing this reservation, never the version
        // from before our own write. The normal task sheet has no calendar check.
        definitelyUnsent = false
        let checkLinks = store.reviewRevisionCheck()
        let receipt: TaskReceipt
        do {
            receipt = try await OmniAutomation.checkingBeforeDispatch({
                try meeting?.checkOnQueue()
                // Calendar and editor checks can suspend this lane long after
                // the initial ledger check. Pin both reservations at handoff.
                try creation?.check()
                try checkLinks()
                try checkLease()
            }) {
                try await authorization().scoped {
                    if let project {
                        guard meeting != nil, let bridge = destination as? OmniFocusBridge,
                              project.after.title.utf8.elementsEqual(request.title.utf8)
                        else { throw TaskNotCreated(MeetingActionPolicy.changed.message) }
                        return try await bridge.createMeetingTask(project)
                    }
                    return try await destination.create(request)
                }
            }
        } catch let error as TaskNotCreated {
            do {
                try store.checkReservation(reservation)
                try store.remove(id: route.id)
                definitelyUnsent = true
            }
            catch {
                TaskLinkPolicy.log.error("Preflight rejected, local reservation could not be removed")
                throw Problem("未创建任务。本机记录清理失败，请重新载入并移除待核对记录。")
            }
            throw error
        } catch {
            TaskLinkPolicy.log.error("No reliable task receipt, retained reservation")
            throw Problem(TaskLinkPolicy.confirmUnknown)
        }
        do {
            try store.checkReservation(reservation)
            try creation?.checkReceipt(receipt.id)
            try store.bind(id: route.id, remoteID: receipt.id)
        }
        catch {
            TaskLinkPolicy.log.error("Task receipt could not be committed")
            throw Problem("任务已提交，关联未保存。请重新载入并粘贴 OmniFocus 任务链接，勿重复创建。")
        }
    }

    func refresh(_ key: EntryKey) async throws {
        try begin()
        defer { busy = false }
        let ids = store.items.filter { $0.key == key }.compactMap(\.remoteID)
        guard !ids.isEmpty else { throw Problem("本文还没有可刷新的任务。") }
        let permit = authorization()
        try permit.checkSettings()
        let statuses = try await permit.scoped { try await destination.statuses(ids) }
        guard permit.current, canAccess() else { throw ExtensionPreferences.unavailable }
        try permit.withMergeAccess {
            try store.refresh(key: key, statuses: statuses)
        }
    }

    func recover(_ item: TaskLink, pasted: String) async throws {
        try begin()
        defer { busy = false }
        guard item.remoteID == nil, store.items.contains(item) else { throw TaskLinkArchivePolicy.stale }
        let id = try TaskLinkPolicy.taskID(pasted)
        guard ExistingTaskLink.isCurrent(id, catalog: catalog()) else { throw OmniCompletionAccess.history }
        guard !store.items.contains(where: { $0.remoteID == id }) else { throw TaskLinkArchivePolicy.duplicateID }
        let lease = try store.beginRecovery(item)
        defer { withExtendedLifetime(lease) {} }
        let permit = authorization()
        try permit.checkSettings()
        let reply = try await permit.scoped { try await destination.statuses([id]) }
        guard permit.current, canAccess() else { throw ExtensionPreferences.unavailable }
        guard reply.count == 1, let status = reply[id], status != .missing else {
            throw Problem("未找到此任务，请核对链接和当前 OmniFocus 数据库。")
        }
        guard ExistingTaskLink.isCurrent(id, catalog: catalog()) else { throw OmniCompletionAccess.history }
        try permit.withMergeAccess {
            try store.checkReservation(item)
            guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
            try store.bind(id: item.id, remoteID: id, status: status)
        }
    }
}

enum ReadingDestination: Equatable {
    case document(EntryKey)
    case task(TaskBacklink)
    case companion(OmniCompanionRoute)
    case calendarTask(UUID)

    init?(_ url: URL) {
        if let token = CalendarEventMarker.token(url) { self = .calendarTask(token) }
        else if let route = OmniCompanionRoute(url) { self = .companion(route) }
        else if let link = TaskBacklink.parse(url) { self = .task(link) }
        else if let key = Desktop.destination(url) { self = .document(key) }
        else { return nil }
    }
}

extension Workspace {
    func showTaskLinks(_ entry: Entry, anchor: Clipping? = nil) {
        guard omniEnabled, panel == nil, !inProgress, !taskTransfer.busy else { return }
        guard isTaskSourceCurrent(entry), anchor == nil ||
            (anchor?.key == entry.id && anchor?.modified == entry.doc.modified) else {
            notify("文档已变化，请重新打开。")
            return
        }
        plans.reload()
        panel = .taskLinks(entry, anchor)
    }

    func isTaskSourceCurrent(_ entry: Entry) -> Bool {
        guard let shelf = shelves.first(where: { $0.id == entry.library.id }),
              shelf.mode == entry.mode, shelf.library.revision == entry.library.revision else { return false }
        return shelf.library.documents.contains { $0.id == entry.doc.id && $0.modified == entry.doc.modified }
    }

    /// Opening a backlink never invokes the external destination or edits the library.
    func follow(_ target: ReadingDestination) {
        switch target {
        case let .calendarTask(token):
            // Cold launch calls follow before refresh releases its editor lease.
            if inProgress { search(prefer: current ?? local.last) }
            Task { @MainActor [weak self] in await self?.inspectCalendarTask(token) }
        case let .companion(route):
            inspectCompanion(route)
        case let .document(key):
            clippingTarget = nil
            navigate(key)
        case let .task(link):
            clippingTarget = nil
            navigate(link.key)
            guard omniEnabled, containsDocument(link.key) else { return }
            taskLinks.reload()
            guard let item = taskLinks.items.first(where: { $0.id == link.id && $0.key == link.key }) else {
                notify(taskLinks.issue ?? "本机没有这条关联，已打开来源文档。")
                return
            }
            guard let anchor = item.anchor else { return }
            do { clippingTarget = try ClippingTarget(anchor, in: shelves) }
            catch { notify("原文已变化或有多处匹配，已打开文档，未标记段落。") }
        }
    }
}
