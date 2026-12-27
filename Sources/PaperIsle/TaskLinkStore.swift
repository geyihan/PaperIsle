import Combine
import Foundation
import IsleCore
import OSLog

enum TaskLinkArchivePolicy: LocalArchivePolicy {
    static let file = "task-links.json"
    static let schema = 1
    static let maxItems = 2_000
    static let maxBytes = 16 * Policy.mebibyte
    // Leave room for the remote ID, status and timestamp before sending each task.
    static let pendingAllowance = 512
    static let log = Logger(subsystem: Policy.subsystem, category: "task-links")
    static let unavailable = Problem("本机任务关联记录无法读取。原文件已保留，请检查后重新加载。")
    static let stale = Problem("本机任务关联已变化，请重新加载后核对。")
    static let failed = Problem("任务关联未保存，请检查本机目录权限和磁盘空间。")
    static let full = Problem("本机任务关联已达容量上限，请先移除不需要的关联。")
    static let documentFull = Problem("每篇文档最多关联 \(TaskLinkPolicy.maxPerDocument) 个任务。")
    static let pending = Problem("这篇文档已有同名任务待核对，请先在 OmniFocus 中检查。")
    static let invalidID = Problem("任务标识无效，无法保存关联。")
    static let duplicateID = Problem("这个任务已关联，请检查已有记录。")
    static let mismatch = Problem("任务状态与当前文档的关联不一致，已保留上次结果。")
    static let invalidAnchor = Problem("原文位置与当前文档不一致，请重新选择文字。")
    static let meetingAction = Problem("纪要行动项仍在使用此链接。请先在「核对行动项关联」中核实并解除关联。")
}

struct TaskLink: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let key: EntryKey
    let anchor: Clipping?
    let title: String
    let created: Date
    var remoteID: String?
    var status: TaskLinkStatus?
    var checked: Date?
    // A local attachment verifies the cached task at creation time. Keep the
    // earlier observation separately so it never looks like a fresh remote read.
    var snapshotAt: Date?

    var observedAt: Date? { checked == created ? snapshotAt ?? checked : checked }

    func validate() throws {
        try TaskLinkPolicy.validateTitle(title)
        if let anchor {
            try anchor.validate()
            guard anchor.key == key, anchor.quote == anchor.quote.clean else {
                throw TaskLinkArchivePolicy.invalidAnchor
            }
        }
        guard created > .distantPast, created < .distantFuture else { throw TaskLinkArchivePolicy.unavailable }
        if let remoteID {
            guard TaskLinkPolicy.validID(remoteID), status != nil,
                  let checked, checked >= created, checked < .distantFuture else {
                throw TaskLinkArchivePolicy.unavailable
            }
            if let snapshotAt {
                try PlanPolicy.validateDate(snapshotAt)
                guard snapshotAt <= created else { throw TaskLinkArchivePolicy.unavailable }
            }
        } else if status != nil || checked != nil || snapshotAt != nil {
            throw TaskLinkArchivePolicy.unavailable
        }
    }
}

/// Only an explicit receipt resolves a reservation. An interrupted submission
/// survives restart as pending and cannot fire a second time on its own.
@MainActor
final class TaskLinkStore: ObservableObject {
    private typealias Settings = TaskLinkArchivePolicy
    private typealias File = LocalArchiveFile<Settings>
    private enum Operation: String { case reserve, attach, bind, refresh, remove }

    private struct Archive: Codable {
        private enum CodingKeys: CodingKey { case schema, items }
        let schema: Int
        let items: [TaskLink]

        init(_ items: [TaskLink]) {
            schema = Settings.schema
            self.items = items
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard try container.decode(Int.self, forKey: .schema) == Settings.schema else {
                throw Settings.unavailable
            }
            var rows = try container.nestedUnkeyedContainer(forKey: .items)
            var records = [TaskLink]()
            var localIDs = Set<UUID>(), remoteIDs = Set<String>()
            var counts = [EntryKey: Int](), pending = [EntryKey: Set<String>]()
            while !rows.isAtEnd {
                guard records.count < Settings.maxItems else { throw Settings.full }
                let item = try rows.decode(TaskLink.self)
                try item.validate()
                counts[item.key, default: .zero] += 1
                guard counts[item.key, default: .zero] <= TaskLinkPolicy.maxPerDocument,
                      localIDs.insert(item.id).inserted else { throw Settings.unavailable }
                if let remoteID = item.remoteID {
                    guard remoteIDs.insert(remoteID).inserted else { throw Settings.duplicateID }
                } else {
                    let name = Organization.key(item.title)
                    guard pending[item.key, default: []].insert(name).inserted else { throw Settings.pending }
                }
                records.append(item)
            }
            self.init(records)
        }
    }

    private let home: URL
    private var baseline: Data? {
        didSet { cachedReportDigest = nil }
    }
    private var cachedReportDigest: Data?
    var reportDigest: Data {
        if let cachedReportDigest { return cachedReportDigest }
        let value = ReportSourceStamp.digest(baseline)
        cachedReportDigest = value
        return value
    }
    @Published private(set) var items = [TaskLink]()
    @Published private(set) var issue: String?

    init(home: URL = Desktop.home) {
        self.home = home
        reload()
    }

    func reload() {
        do {
            let data = try File(home: home).read()
            if issue == nil, baseline == data { return }
            let links = try data.map { try JSONDecoder().decode(Archive.self, from: $0).items } ?? []
            baseline = data
            items = links
            issue = nil
            Settings.log.info("Loaded task links, count \(links.count, privacy: .public)")
        } catch {
            baseline = nil
            issue = Settings.unavailable.message
            items = []
            Settings.log.error("Task link archive unavailable, writes suspended")
        }
    }

    func reviewRevisionCheck() -> @Sendable () throws -> Void {
        { [home, baseline, issue] in
            guard issue == nil else { throw Settings.unavailable }
            guard try File(home: home).read() == baseline else { throw Settings.stale }
        }
    }

    func checkRevision() throws {
        guard issue == nil else { throw Settings.unavailable }
        guard try File(home: home).read() == baseline else { throw Settings.stale }
    }

    /// Local saves advance the in-memory baseline too. Keep the original
    /// revision so a write from this same store cannot validate its old view.
    func monitorRevision() async throws {
        let original = baseline
        try await File.monitor(home: home, allowMissing: original == nil) {
            guard baseline == original else { throw Settings.stale }
            try checkRevision()
        }
    }

    func reserve(id: UUID, key: EntryKey, anchor: Clipping?, title: String) throws {
        _ = try reserve(id: id, key: key, anchor: anchor, title: title, verify: {})
    }

    func reserve(id: UUID, key: EntryKey, anchor: Clipping?, title: String,
                 verify: () throws -> Void) throws -> TaskLink {
        let link = TaskLink(id: id, key: key, anchor: anchor, title: title, created: Date())
        try insert(link, operation: .reserve, verify: verify)
        return link
    }

    /// Document sends and manual recovery share the same nonblocking lease.
    /// Their pending records live in the link archive, not the plan checkpoint.
    func beginDispatch() throws -> OmniWriteCheckpoint.Lease {
        let lease = try OmniWriteCheckpoint(home: home).acquire()
        guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
        try checkRevision()
        return lease
    }

    /// Recovery must never compete with the host reply still in flight
    /// in a different window or process.
    func beginRecovery(_ original: TaskLink) throws -> OmniWriteCheckpoint.Lease {
        let lease = try beginDispatch()
        try checkReservation(original)
        return lease
    }

    /// The store may have reloaded while the request waited. A reused UUID
    /// or a recovered receipt must never be removed or bound by the old job.
    func checkReservation(_ original: TaskLink) throws {
        guard original.remoteID == nil, let live = items.first(where: { $0.id == original.id }),
              live == original, live.title.utf8.elementsEqual(original.title.utf8)
        else { throw Settings.stale }
    }

    /// Already synchronized tasks have a verified identity. Never create a
    /// pending reservation or ask the remote application to create a task.
    func attach(_ link: TaskLink, verify: () throws -> Void) throws {
        guard let id = link.remoteID, !TaskLinkPolicy.isOccurrenceID(id),
              link.snapshotAt != nil, link.checked == link.created,
              link.status == .open || link.status == .completed else { throw Settings.invalidID }
        guard !items.contains(where: { $0.remoteID == id }) else { throw Settings.duplicateID }
        try insert(link, operation: .attach, verify: verify)
    }

    private func insert(_ link: TaskLink, operation: Operation, verify: () throws -> Void = {}) throws {
        guard issue == nil else { throw Settings.unavailable }
        try link.validate()
        guard !items.contains(where: { $0.id == link.id }) else { throw Settings.stale }
        try checkCapacity(for: link.key, title: link.title)
        try publish([link] + items, operation: operation, verify: verify)
    }

    func checkCapacity(for key: EntryKey, title: String) throws {
        guard items.count < Settings.maxItems else { throw Settings.full }
        let siblings = items.filter { $0.key == key }
        let name = Organization.key(title)
        guard !siblings.contains(where: { $0.remoteID == nil && Organization.key($0.title) == name }) else {
            throw Settings.pending
        }
        guard siblings.count < TaskLinkPolicy.maxPerDocument else { throw Settings.documentFull }
    }

    func bind(id: UUID, remoteID: String, status: TaskLinkStatus = .open) throws {
        guard issue == nil else { throw Settings.unavailable }
        guard TaskLinkPolicy.validID(remoteID) else { throw Settings.invalidID }
        guard let index = items.firstIndex(where: { $0.id == id && $0.remoteID == nil }) else {
            throw Settings.stale
        }
        guard !items.contains(where: { $0.remoteID == remoteID }) else { throw Settings.duplicateID }
        var next = items
        next[index].remoteID = remoteID
        next[index].status = status
        next[index].checked = Date()
        try next[index].validate()
        try publish(next, operation: .bind)
    }

    func refresh(key: EntryKey, statuses: [String: TaskLinkStatus]) throws {
        guard issue == nil else { throw Settings.unavailable }
        guard !statuses.isEmpty, statuses.count <= TaskLinkPolicy.maxPerDocument,
              statuses.keys.allSatisfy(TaskLinkPolicy.validID) else { throw Settings.mismatch }
        var next = items
        let checked = Date()
        var updated = 0
        for index in items.indices where items[index].key == key {
            guard let remoteID = items[index].remoteID else { continue }
            guard let status = statuses[remoteID] else { throw Settings.mismatch }
            next[index].status = status
            next[index].checked = checked
            next[index].snapshotAt = nil
            try next[index].validate()
            updated += 1
        }
        guard updated == statuses.count else { throw Settings.mismatch }
        try publish(next, operation: .refresh)
    }

    /// Both user-facing removals share the dispatch lease. A preflight rollback
    /// already owns that lease and uses remove(id:) after checking its reservation.
    func removeDocumentLink(_ link: TaskLink, verify: () throws -> Void = {}) throws {
        // Presentation rows can use a newer title and status. A pending row,
        // however, must still be the exact reservation the user confirmed.
        guard let saved = items.first(where: { $0.id == link.id }),
              saved.key == link.key, saved.remoteID == link.remoteID, saved.anchor == link.anchor
        else { throw Settings.stale }
        if saved.remoteID == nil { try checkReservation(link) }
        let lease = try OmniWriteCheckpoint(home: home).acquire()
        defer { withExtendedLifetime(lease) {} }
        try remove(id: saved.id) {
            try verify()
            guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
            // Read the ledger under the same directory lock as the link commit.
            // A receipt may have been saved before the ledger advanced.
            let ledger = try MeetingActionLedger(home: home)
            for row in ledger.rows {
                guard case .remote(let id, _) = row.task, id == saved.id else { continue }
                guard row.state == .reserved, saved.remoteID == nil else {
                    Settings.log.warning("Retained task link referenced by a meeting action")
                    throw Settings.meetingAction
                }
                // Removing an unconfirmed outbox entry leaves the ledger
                // reservation intact for a separate, explicit orphan review.
                guard row.key == saved.key, saved.anchor == nil,
                      row.anchor.titleDigest == LibraryFormat.sha(Data(Organization.key(saved.title).utf8))
                else { throw Settings.stale }
            }
        }
    }

    func remove(id: UUID, verify: () throws -> Void = {}) throws {
        guard issue == nil else { throw Settings.unavailable }
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw Settings.stale }
        var next = items
        next.remove(at: index)
        try publish(next, operation: .remove, verify: verify)
    }

    private func publish(_ next: [TaskLink], operation: Operation, verify: () throws -> Void = {}) throws {
        let trace = UUID().uuidString
        Settings.log.info("Task link \(operation.rawValue, privacy: .public) started \(trace, privacy: .public)")
        do {
            let bytes = try JSONEncoder().encode(Archive(next))
            let inserting = operation == .reserve || operation == .attach
            let pending = inserting ? next.lazy.filter { $0.remoteID == nil }.count : .zero
            guard bytes.count <= Settings.maxBytes - pending * Settings.pendingAllowance else { throw Settings.full }
            let file = try File(home: home)
            try file.exclusively {
                try verify()
                try file.replaceLocked(bytes, replacing: baseline)
            }
            baseline = bytes
            items = next
            Settings.log.info("Task link commit \(trace, privacy: .public) finished, count \(next.count, privacy: .public)")
        } catch {
            Settings.log.error("Task link commit failed \(trace, privacy: .public)")
            throw error as? Problem ?? Settings.failed
        }
    }
}
