import Foundation
import IsleCore
import OSLog

enum MeetingActionLedgerPolicy: LocalArchivePolicy {
    static let file = "meeting-action-ledger.json"
    static let schema = 1
    static let maxEntries = 4_096
    static let maxBytes = 8 * Policy.mebibyte
    // Reserve the longest ASCII receipt and the JSON field overhead before
    // dispatch. A later sync may also need to append the review UUID.
    static let receiptBytes = TaskLinkPolicy.maxID + 32
    static let identityBytes = 64
    static let unavailable = Problem("行动项关联记录不可用，已停止写入并保留原文件。")
    static let full = Problem("本机行动项关联记录容量不足，未添加新关联。")
    static let stale = Problem("行动项或任务关联已变化，请重新核对。")
    static let duplicate = Problem("行动项或任务已有绑定或待核对记录，未重复关联。")
}

enum MeetingActionTask: Codable, Hashable, Sendable {
    case local(id: UUID)
    case remote(linkID: UUID, remoteID: String?)
}

/// A reservation is evidence of an attempted operation, never an instruction
/// to create a task. Only references and fingerprints belong in this file.
struct MeetingActionBinding: Codable, Equatable, Identifiable, Sendable {
    private typealias Rule = MeetingActionLedgerPolicy
    enum State: String, Codable, Sendable { case reserved, bound }

    let id: UUID
    let occurrence: String
    let key: EntryKey
    var anchor: MeetingActionAnchor
    var task: MeetingActionTask
    var projectID: String?
    // Immediate parent first. An unknown path differs from a verified root.
    var folderPath: [String]?
    var reviewIdentity: UUID?
    var customerID: String?
    var state: State

    init(id: UUID = UUID(), occurrence: String, key: EntryKey, anchor: MeetingActionAnchor,
         task: MeetingActionTask, projectID: String? = nil, folderPath: [String]? = nil,
         reviewIdentity: UUID? = nil, customerID: String? = nil, state: State = .reserved) {
        self.id = id
        self.occurrence = occurrence
        self.key = key
        self.anchor = anchor
        self.task = task
        self.projectID = projectID
        self.folderPath = folderPath
        self.reviewIdentity = reviewIdentity
        self.customerID = customerID
        self.state = state
    }

    init(from decoder: Decoder) throws {
        let input = try decoder.container(keyedBy: CodingKeys.self)
        id = try input.decode(UUID.self, forKey: .id)
        occurrence = try input.decode(String.self, forKey: .occurrence)
        key = try input.decode(EntryKey.self, forKey: .key)
        anchor = try input.decode(MeetingActionAnchor.self, forKey: .anchor)
        task = try input.decode(MeetingActionTask.self, forKey: .task)
        projectID = try input.decodeIfPresent(String.self, forKey: .projectID)
        reviewIdentity = try input.decodeIfPresent(UUID.self, forKey: .reviewIdentity)
        customerID = try input.decodeIfPresent(String.self, forKey: .customerID)
        state = try input.decode(State.self, forKey: .state)
        if input.contains(.folderPath), try !input.decodeNil(forKey: .folderPath) {
            var folders = try input.nestedUnkeyedContainer(forKey: .folderPath)
            var path = [String]()
            while !folders.isAtEnd {
                guard path.count < PlanPolicy.maxDepth else { throw Rule.unavailable }
                path.append(try folders.decode(String.self))
            }
            folderPath = path
        }
    }

    func validate() throws {
        try anchor.validate()
        guard LibraryFormat.validDigest(occurrence),
              projectID.map(SOPRun.validID) ?? true,
              customerID.map(SOPRun.validID) ?? true,
              customerID == nil || folderPath != nil,
              projectID != nil || (folderPath == nil && customerID == nil)
        else { throw Rule.unavailable }
        if let folderPath {
            guard folderPath.count <= PlanPolicy.maxDepth, folderPath.allSatisfy(SOPRun.validID),
                  Set(folderPath).count == folderPath.count,
                  customerID.map(folderPath.contains) ?? true else { throw Rule.unavailable }
        }
        switch task {
        case .local(let id):
            guard reviewIdentity == nil || reviewIdentity == id else { throw Rule.unavailable }
        case .remote(_, let remoteID):
            guard (state == .bound) == (remoteID != nil), remoteID.map(SOPRun.validID) ?? true,
                  remoteID != nil || reviewIdentity == nil else { throw Rule.unavailable }
        }
    }

    fileprivate func permits(_ next: Self) -> Bool {
        guard next.id == id, next.key == key, next.occurrence == occurrence,
              state == .reserved || next.state == .bound,
              reviewIdentity == nil || next.reviewIdentity == reviewIdentity else { return false }
        switch (task, next.task) {
        case (.local, .local): return task == next.task
        case let (.remote(link, receipt), .remote(nextLink, nextReceipt)):
            return link == nextLink && (receipt == nil || nextReceipt == receipt)
        default: return false
        }
    }

    fileprivate var reservedBytes: Int {
        let identity = reviewIdentity == nil ? Rule.identityBytes : .zero
        if case .remote(_, nil) = task { return identity + Rule.receiptBytes }
        return identity
    }
}

struct MeetingActionLedger: Sendable {
    typealias Rule = MeetingActionLedgerPolicy
    private typealias File = LocalArchiveFile<Rule>
    private enum Operation: String { case insert, update, unlink, refresh }

    private struct Position: Hashable {
        let key: EntryKey
        let edition: String
        let line: Int
    }

    private struct Archive: Codable {
        let schema: Int
        let revision: UUID
        let rows: [MeetingActionBinding]

        init(_ rows: [MeetingActionBinding]) throws {
            schema = Rule.schema
            revision = UUID()
            self.rows = rows
            try validate()
        }

        init(from decoder: Decoder) throws {
            let input = try decoder.container(keyedBy: CodingKeys.self)
            schema = try input.decode(Int.self, forKey: .schema)
            guard schema == Rule.schema else { throw Rule.unavailable }
            revision = try input.decode(UUID.self, forKey: .revision)
            var source = try input.nestedUnkeyedContainer(forKey: .rows)
            var records = [MeetingActionBinding]()
            while !source.isAtEnd {
                guard records.count < Rule.maxEntries else { throw Rule.full }
                records.append(try source.decode(MeetingActionBinding.self))
            }
            rows = records
            try validate()
        }

        // MeetingBook maps a meeting to exactly one note in both directions.
        // Line numbers can be reused across editions. Task instances cannot.
        private func validate() throws {
            guard rows.count <= Rule.maxEntries else { throw Rule.full }
            var notes = [String: EntryKey](), occurrences = [EntryKey: String]()
            var nodes = Set<UUID>(), positions = Set<Position>()
            var links = Set<UUID>(), receipts = Set<String>(), instances = Set<UUID>()
            for row in rows {
                try row.validate()
                let position = Position(key: row.key, edition: row.anchor.bodyDigest, line: row.anchor.lineNumber)
                guard notes[row.occurrence, default: row.key] == row.key,
                      occurrences[row.key, default: row.occurrence] == row.occurrence,
                      nodes.insert(row.id).inserted, positions.insert(position).inserted else { throw Rule.duplicate }
                notes[row.occurrence] = row.key
                occurrences[row.key] = row.occurrence
                switch row.task {
                case .local(let id):
                    guard instances.insert(id).inserted else { throw Rule.duplicate }
                case .remote(let linkID, let remoteID):
                    guard links.insert(linkID).inserted else { throw Rule.duplicate }
                    if let remoteID, !receipts.insert(remoteID).inserted { throw Rule.duplicate }
                    if let identity = row.reviewIdentity, !instances.insert(identity).inserted { throw Rule.duplicate }
                }
            }
        }
    }

    let home: URL
    let rows: [MeetingActionBinding]
    private let baseline: Data?
    subscript(_ id: UUID) -> MeetingActionBinding? { rows.first { $0.id == id } }

    init(home: URL) throws {
        self.home = home
        do {
            baseline = try File(home: home).read()
            rows = try baseline.map { try JSONDecoder().decode(Archive.self, from: $0).rows } ?? []
        } catch {
            MeetingPolicy.log.error("Meeting action ledger rejected")
            throw Rule.unavailable
        }
    }

    private init(home: URL, rows: [MeetingActionBinding], baseline: Data) {
        self.home = home
        self.rows = rows
        self.baseline = baseline
    }

    func check() throws {
        guard try File(home: home).read() == baseline else { throw Rule.stale }
    }

    func insert(_ binding: MeetingActionBinding, verify: () throws -> Void = {}) throws -> Self {
        guard rows.count < Rule.maxEntries else { throw Rule.full }
        return try publish(rows + [binding], operation: .insert, verify: verify)
    }

    func update(_ binding: MeetingActionBinding, replacing expected: MeetingActionBinding,
                verify: () throws -> Void = {}) throws -> Self {
        guard let index = rows.firstIndex(of: expected), expected.permits(binding) else { throw Rule.stale }
        var next = rows
        next[index] = binding
        return try publish(next, operation: .update, verify: verify)
    }

    func unlink(_ binding: MeetingActionBinding, verify: () throws -> Void = {}) throws -> Self {
        guard let index = rows.firstIndex(of: binding) else { throw Rule.stale }
        var next = rows
        next.remove(at: index)
        return try publish(next, operation: .unlink, verify: verify)
    }

    /// Checking one item changes the edition of the whole note. Refresh only
    /// the supplied matches of that edition, together or not at all.
    func refreshAnchors(_ replacements: [UUID: MeetingActionAnchor], key: EntryKey, from bodyDigest: String,
                        verify: () throws -> Void = {}) throws -> Self {
        guard let edition = replacements.values.first?.bodyDigest, replacements.count <= rows.count,
              LibraryFormat.validDigest(bodyDigest) else { throw Rule.stale }
        var next = rows, remaining = replacements
        for index in rows.indices {
            let row = rows[index]
            guard let anchor = remaining.removeValue(forKey: row.id) else { continue }
            try anchor.validate()
            guard row.key == key, row.anchor.bodyDigest == bodyDigest, anchor.bodyDigest == edition,
                  anchor.lineNumber == row.anchor.lineNumber, anchor.titleDigest == row.anchor.titleDigest
            else { throw Rule.stale }
            next[index].anchor = anchor
        }
        guard remaining.isEmpty else { throw Rule.stale }
        return try publish(next, operation: .refresh, verify: verify)
    }

    // All writers share the home lock. The verifier may check sibling files
    // under that lock, but must not attempt another write or suspend.
    private func publish(_ next: [MeetingActionBinding], operation: Operation,
                         verify: () throws -> Void) throws -> Self {
        do {
            let data = try JSONEncoder().encode(Archive(next))
            let reserved = next.reduce(Int.zero) { $0 + $1.reservedBytes }
            guard data.count <= Rule.maxBytes,
                  operation == .unlink || data.count <= Rule.maxBytes - reserved else { throw Rule.full }
            let file = try File(home: home)
            try file.exclusively {
                try verify()
                try file.replaceLocked(data, replacing: baseline)
            }
            MeetingPolicy.log.info("Meeting action ledger committed: \(operation.rawValue, privacy: .public)")
            return Self(home: home, rows: next, baseline: data)
        } catch {
            MeetingPolicy.log.warning("Meeting action ledger write stopped: \(operation.rawValue, privacy: .public)")
            throw error
        }
    }
}
