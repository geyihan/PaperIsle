import Foundation
import IsleCore
import OSLog

/// Immutable drafts snapshot. A failed mutation leaves both this snapshot and
/// the previous archive intact. The caller adopts the result after success.
struct DraftStore: Sendable {
    private typealias File = LocalArchiveFile<DraftPolicy>
    private struct Archive: Codable {
        private enum CodingKeys: CodingKey { case schema, items }
        let schema: Int
        let items: [DraftRecord]

        init(_ items: [DraftRecord]) throws {
            guard items.count <= DraftPolicy.maxItems else { throw DraftPolicy.full }
            guard Set(items.map(\.id)).count == items.count else { throw DraftPolicy.unavailable }
            schema = DraftPolicy.schema
            self.items = items
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard try container.decode(Int.self, forKey: .schema) == DraftPolicy.schema else {
                throw DraftPolicy.unavailable
            }
            var rows = try container.nestedUnkeyedContainer(forKey: .items)
            var loaded = [DraftRecord]()
            while !rows.isAtEnd {
                guard loaded.count < DraftPolicy.maxItems else { throw DraftPolicy.full }
                loaded.append(try rows.decode(DraftRecord.self))
            }
            try self.init(loaded)
        }
    }

    private let home: URL
    private let baseline: Data?
    let items: [DraftRecord]

    static func load(home: URL = Desktop.home) throws -> Self {
        do {
            let data = try File(home: home).read()
            let items = try data.map { try JSONDecoder().decode(Archive.self, from: $0).items } ?? []
            DraftPolicy.log.info("Loaded drafts: \(items.count, privacy: .public)")
            return Self(home: home, baseline: data, items: items)
        } catch {
            DraftPolicy.log.error("Draft archive unavailable; writes suspended")
            throw DraftPolicy.unavailable
        }
    }

    /// A resumed or unchanged tab can skip its last write. Before releasing
    /// that editor verify its draft still exists, even after an external edit.
    func verify(_ expected: [DraftRecord]) throws {
        guard !expected.isEmpty else { return }
        let current: [DraftRecord]
        do {
            let data = try File(home: home).read()
            if data == baseline { current = items }
            else if let data { current = try JSONDecoder().decode(Archive.self, from: data).items }
            else { current = [] }
        } catch { throw DraftPolicy.unavailable }
        guard expected.allSatisfy({ record in
            current.contains { $0 == record && $0.body.utf8.elementsEqual(record.body.utf8) }
        }) else {
            DraftPolicy.log.error("Draft checkpoint changed before close")
            throw DraftPolicy.stale
        }
    }

    func saving(_ record: DraftRecord, replacingCommitted committed: DraftRecord? = nil) throws -> Self {
        let prior = items.first(where: { $0.id == record.id })
        if let committed {
            // A completed document save changed the base. Replace its exact
            // leftover snapshot in one publication, without a delete/write gap.
            guard prior == committed, record.canFollowSave(of: committed) else { throw DraftPolicy.stale }
        } else if let prior, !record.canReplace(prior) {
            DraftPolicy.log.error("Rejected stale draft replacement")
            throw DraftPolicy.stale
        }
        return try commit([record] + items.filter { $0.id != record.id })
    }

    func removing(_ id: UUID) throws -> Self {
        guard items.contains(where: { $0.id == id }) else { throw DraftPolicy.stale }
        return try commit(items.filter { $0.id != id })
    }

    private func commit(_ items: [DraftRecord]) throws -> Self {
        let trace = UUID().uuidString
        DraftPolicy.log.info("Draft commit started \(trace, privacy: .public)")
        do {
            let bytes = try JSONEncoder().encode(Archive(items))
            guard bytes.count <= DraftPolicy.maxBytes else { throw DraftPolicy.full }
            try File(home: home).publish(bytes, replacing: baseline, retryDelays: DraftPolicy.lockRetryMicroseconds)
            DraftPolicy.log.info("Draft commit finished \(trace, privacy: .public), count \(items.count, privacy: .public)")
            return Self(home: home, baseline: bytes, items: items)
        } catch {
            DraftPolicy.log.error("Draft commit failed \(trace, privacy: .public)")
            throw error as? Problem ?? DraftPolicy.writeFailure
        }
    }
}
