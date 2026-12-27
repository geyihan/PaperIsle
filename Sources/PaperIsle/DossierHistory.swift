import Foundation
import IsleCore
import OSLog

enum DossierHistoryPolicy: LocalArchivePolicy {
    static let file = "dossier-history.json"
    static let schema = 1
    static let maxBytes = 2 * Policy.mebibyte
    static let maxRows = 4_096
    static let maxSnapshots = 32
    static let unavailable = Problem("本机项目档案不可用，已保留原文件。")
    static let stale = Problem("项目或留档记录已变化，请重新打开项目档案。")
    static let duplicate = Problem("与最近一次留档一致，未重复保存。")
    static let full = Problem("本机项目档案已达到容量上限，已保留其他项目和范围的记录。")
}

/// The archive is read and the proposed replacement prepared off the main
/// actor. Only the current scope's records are exposed to a dossier session.
struct ProjectDossierHistory: Sendable {
    private typealias Rule = DossierHistoryPolicy
    private typealias File = LocalArchiveFile<Rule>

    private struct Archive: Codable {
        let schema: Int
        let revision: UUID
        let rows: [DossierHistorySnapshot]
        let truncated: [Data]
        let checksum: Data

        init(rows: [DossierHistorySnapshot] = [], truncated: [Data] = []) throws {
            schema = Rule.schema
            revision = UUID()
            self.rows = rows
            self.truncated = truncated
            checksum = try Self.digest(revision, rows, truncated)
        }

        // Catch damage that leaves a syntactically valid date or count.
        // This checksum is not proof of permission to open the current scope.
        private static func digest(_ revision: UUID, _ rows: [DossierHistorySnapshot],
                                   _ truncated: [Data]) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var data = Data(revision.uuidString.utf8)
            data.append(try encoder.encode(rows))
            data.append(try encoder.encode(truncated))
            return MaterialVersion.digest(data)
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            schema = try fields.decode(Int.self, forKey: .schema)
            guard schema == Rule.schema else { throw Rule.unavailable }
            revision = try fields.decode(UUID.self, forKey: .revision)
            var input = try fields.nestedUnkeyedContainer(forKey: .rows)
            var records = [DossierHistorySnapshot]()
            var latest = [Data: DossierHistorySnapshot](), counts = [Data: Int]()
            while !input.isAtEnd {
                try Task.checkCancellation()
                guard records.count < Rule.maxRows else { throw Rule.unavailable }
                let row = try input.decode(DossierHistorySnapshot.self)
                try row.validate()
                if let prior = latest[row.scope] {
                    guard prior.date < row.date, prior.synced <= row.synced, !row.hasSameFacts(as: prior)
                    else { throw Rule.unavailable }
                }
                counts[row.scope, default: .zero] += 1
                guard counts[row.scope, default: .zero] <= Rule.maxSnapshots else { throw Rule.unavailable }
                latest[row.scope] = row
                records.append(row)
            }
            rows = records

            var limits = try fields.nestedUnkeyedContainer(forKey: .truncated)
            var scopes = [Data]()
            while !limits.isAtEnd {
                let key = try limits.decode(Data.self)
                guard counts.removeValue(forKey: key) == Rule.maxSnapshots else { throw Rule.unavailable }
                scopes.append(key)
            }
            truncated = scopes
            checksum = try fields.decode(Data.self, forKey: .checksum)
            guard try checksum == Self.digest(revision, rows, truncated) else { throw Rule.unavailable }
        }

        static func read(_ bytes: Data?) throws -> Self {
            do {
                guard let bytes else { return try Self() }
                return try JSONDecoder().decode(Self.self, from: bytes)
            } catch is CancellationError { throw CancellationError() }
            catch {
                PlanArchivePolicy.log.error("Project dossier history rejected, original retained")
                throw Rule.unavailable
            }
        }

        func appending(_ observation: DossierHistorySnapshot, rotating: Bool) throws -> Data? {
            var next = rows, limits = truncated
            if rotating {
                guard let oldest = next.firstIndex(where: { $0.scope == observation.scope }) else {
                    throw Rule.unavailable
                }
                next.remove(at: oldest)
                if !limits.contains(observation.scope) { limits.append(observation.scope) }
            }
            // Reaching the global limit never evicts another scope's evidence.
            guard next.count < Rule.maxRows else { return nil }
            next.append(observation)
            let data = try JSONEncoder().encode(Self(rows: next, truncated: limits))
            return data.count <= Rule.maxBytes ? data : nil
        }
    }

    private let home: URL
    private let baseline: Data?
    private let prepared: Data?
    let current: DossierHistorySnapshot
    let snapshots: [DossierHistorySnapshot]
    let truncated: Bool
    let difference: DossierHistoryDiff?
    var coverageStart: Date? { snapshots.first?.date }
    var canConfirm: Bool { prepared != nil }
    var atCapacity: Bool { !canConfirm && (snapshots.isEmpty || difference != nil) }

    init(home: URL, input: DeliveryInput, delivery: ProjectDelivery,
         catalog: OmniCatalog, work: PlanWorkScope) throws {
        try input.source.validate()
        try self.init(home: home, context: input.context, delivery: delivery, catalog: catalog,
                      work: work, opened: input.opened, synced: input.synced)
    }

    init(home: URL, context: ReportContext, delivery: ProjectDelivery, catalog: OmniCatalog,
         work: PlanWorkScope, opened: Date, synced: Date) throws {
        let observation = try DossierHistorySnapshot(context: context, delivery: delivery, catalog: catalog,
                                                     work: work, opened: opened, synced: synced)
        self.home = home
        current = observation
        try Task.checkCancellation()
        baseline = try File(home: home).read()
        let archive = try Archive.read(baseline)
        snapshots = archive.rows.filter { $0.scope == observation.scope }
        truncated = archive.truncated.contains(observation.scope)
        if let latest = snapshots.last {
            guard latest.date <= opened, latest.synced <= synced else { throw Rule.stale }
            if observation.hasSameFacts(as: latest) {
                difference = nil
                prepared = nil
                return
            }
            difference = try DossierHistoryDiff(before: latest, after: observation)
        } else {
            difference = nil
        }
        prepared = try archive.appending(observation, rotating: snapshots.count == Rule.maxSnapshots)
        try Task.checkCancellation()
    }

    func difference(from before: DossierHistorySnapshot, to after: DossierHistorySnapshot) throws -> DossierHistoryDiff {
        guard snapshots.contains(before), after == current || snapshots.contains(after) else { throw Rule.stale }
        return try DossierHistoryDiff(before: before, after: after)
    }

    func checkRevision() throws {
        guard try File(home: home).read() == baseline else { throw Rule.stale }
    }

    @MainActor func monitor() async throws {
        try await File.monitor(home: home, allowMissing: baseline == nil) { try checkRevision() }
    }

    func confirm(checking: () throws -> Void) throws {
        try Task.checkCancellation()
        guard let prepared else { throw atCapacity ? Rule.full : Rule.duplicate }
        let file = try File(home: home)
        try file.exclusively {
            try checking()
            try Task.checkCancellation()
            try file.replaceLocked(prepared, replacing: baseline)
        }
        PlanArchivePolicy.log.info("Saved confirmed local project dossier snapshot")
    }

    /// Called only by the explicit remote-cache cleanup. Read under the same
    /// lock and validate even when removing everything. Never reset bad data.
    static func clear(home: URL, checking: () throws -> Void = {}) throws {
        let file = try File(home: home)
        try file.exclusively {
            guard let baseline = try file.read() else { return }
            let archive = try Archive.read(baseline)
            guard !archive.rows.isEmpty else { return }
            let empty = try JSONEncoder().encode(Archive())
            try Task.checkCancellation()
            try checking()
            try file.replaceLocked(empty, replacing: baseline)
            PlanArchivePolicy.log.info("Cleared local project dossier history")
        }
    }
}
