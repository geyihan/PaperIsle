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
            schema = items.contains { $0.pasted != nil } ? DraftPolicy.pictureSchema : DraftPolicy.schema
            self.items = items
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let storedSchema = try container.decode(Int.self, forKey: .schema)
            guard storedSchema == DraftPolicy.schema || storedSchema == DraftPolicy.pictureSchema else {
                throw DraftPolicy.unavailable
            }
            var rows = try container.nestedUnkeyedContainer(forKey: .items)
            var loaded = [DraftRecord]()
            while !rows.isAtEnd {
                guard loaded.count < DraftPolicy.maxItems else { throw DraftPolicy.full }
                loaded.append(try rows.decode(DraftRecord.self))
            }
            try self.init(loaded)
            guard schema == storedSchema else { throw DraftPolicy.unavailable }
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

    /// Before staging new input, check the exact archive observed at
    /// admission, including an absent archive. Do not decode unrelated drafts.
    func verifyArchiveSnapshot(in expectedHome: URL) throws {
        guard home == expectedHome, try File(home: home).read() == baseline else {
            throw DraftPolicy.stale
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
            // A document or organization commit changed the base. Replace its exact
            // leftover snapshot in one publication, without a delete/write gap.
            guard prior == committed, record.canFollowSave(of: committed) else { throw DraftPolicy.stale }
        } else if let prior, !record.canReplace(prior) {
            DraftPolicy.log.error("Rejected stale draft replacement")
            throw DraftPolicy.stale
        }
        return try prepare([record] + items.filter { $0.id != record.id }).publish(recovering: committed != nil)
    }

    func removing(_ id: UUID) throws -> Self {
        guard items.contains(where: { $0.id == id }) else { throw DraftPolicy.stale }
        return try prepare(items.filter { $0.id != id }).publish()
    }

    /// Encode before the MCP receipt transaction. The callback only borrows
    /// the directory lock, so neither the draft queue nor flock is reacquired.
    func prepareApprovedNote(_ record: DraftRecord, in expectedHome: URL) throws
        -> @Sendable (Int32) throws -> DraftStore {
        guard expectedHome == home, MCPNoteDraft.isApproved(record) else { throw DraftPolicy.stale }
        let next: Self
        if let prior = items.first(where: { $0.id == record.id }) {
            // A retry can follow a crash between saving the draft and its
            // receipt. Never overwrite a different title or Unicode spelling.
            guard prior == record, prior.title.utf8.elementsEqual(record.title.utf8),
                  prior.body.utf8.elementsEqual(record.body.utf8),
                  prior.libraryName.utf8.elementsEqual(record.libraryName.utf8) else { throw DraftPolicy.stale }
            next = self
        } else {
            let publication = try prepare([record] + items)
            next = Self(home: home, baseline: publication.bytes, items: publication.records)
        }
        return { [home, baseline] directory in
            try Task.checkCancellation()
            let file = try File(home: home, matchingLockedDirectory: directory)
            guard let bytes = next.baseline else { throw DraftPolicy.unavailable }
            if bytes == baseline {
                guard try file.read() == baseline else { throw DraftPolicy.stale }
            } else {
                try file.replaceLocked(bytes, replacing: baseline) { try Task.checkCancellation() }
            }
            return next
        }
    }

    // Only this store can create a publication. Preflight its exact encoded
    // bytes before the library commit, then compare the baseline again on disk.
    struct Publication {
        fileprivate let store: DraftStore
        fileprivate let records: [DraftRecord]
        fileprivate let bytes: Data

        func publish(recovering: Bool = false) throws -> DraftStore {
            try store.publish(records, bytes: bytes, recovering: recovering)
        }
    }

    func prepareOrganization(from before: Library, to after: Library,
                             updates: [UUID: OrganizationCommit.Update], rewritten: Set<UUID>) throws -> Publication? {
        guard before.id == after.id, before.root == after.root else { throw DraftPolicy.changed }
        var changed = false
        let records = try items.map { record -> DraftRecord in
            guard record.libraryID == before.id, let original = record.original(in: before),
                  !record.matches(after) else { return record }
            if let folder = record.folderID, !after.folders.contains(where: { $0.id == folder }) {
                throw WritingPolicy.folderInUse
            }
            guard record.existing, let current = after.documents.first(where: { $0.id == original.id })
            else { throw DraftPolicy.changed }
            changed = true
            if let update = updates[record.id], update.prior == record {
                // A newer keystroke can already have resolved a conflict in the
                // last checkpoint. Advance the exact live input in this write.
                return try update.input.draft(id: record.id, library: after, original: current, existing: true,
                                              updated: record.updated)
            }
            let raw = EditorInput(library: before, original: original, files: [], recovered: record, asCopy: false)
            let next = try OrganizationCommit.reconcile(raw, original: original, current: current,
                                                        in: after, rewritten: rewritten)
            return try DraftRecord(id: record.id, library: after, original: current, existing: true,
                                   folderID: next.folderID, title: record.title, body: record.body, tags: next.tags,
                                   attributes: record.attributes, fileNames: record.fileNames,
                                   removedNames: record.removedNames, pasted: record.pasted ?? [], updated: record.updated)
        }
        guard try File(home: home).read() == baseline else { throw DraftPolicy.stale }
        guard changed else { return nil }
        return try prepare(records)
    }

    private func prepare(_ records: [DraftRecord]) throws -> Publication {
        let bytes = try JSONEncoder().encode(Archive(records))
        guard bytes.count <= DraftPolicy.maxBytes else { throw DraftPolicy.full }
        return Publication(store: self, records: records, bytes: bytes)
    }

    private func publish(_ items: [DraftRecord], bytes: Data, recovering: Bool) throws -> Self {
        let trace = UUID().uuidString
        DraftPolicy.log.info("Draft commit started \(trace, privacy: .public)")
        do {
            let file = try File(home: home)
            if recovering {
                try file.exclusively(retryDelays: DraftPolicy.lockRetryMicroseconds, busy: DraftPolicy.Contention()) {
                    try file.replaceLocked(bytes, replacing: baseline)
                }
            } else {
                try file.publish(bytes, replacing: baseline, retryDelays: DraftPolicy.lockRetryMicroseconds)
            }
            DraftPolicy.log.info("Draft commit finished \(trace, privacy: .public), count \(items.count, privacy: .public)")
            return Self(home: home, baseline: bytes, items: items)
        } catch {
            DraftPolicy.log.error("Draft commit failed \(trace, privacy: .public)")
            if error is DraftPolicy.Contention { throw error }
            throw error as? Problem ?? DraftPolicy.writeFailure
        }
    }
}
