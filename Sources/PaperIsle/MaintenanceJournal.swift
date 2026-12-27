import CryptoKit
import Foundation
import OSLog
import IsleCore
import IsleStorage

enum MaintenancePolicy: LocalArchivePolicy {
    static let file = "citation-decisions.json"
    static let schema = 1
    static let maxBytes = Policy.maxRecord
    static let maxItems = Policy.maxTopics
    static let unavailable = Problem("无法读写本机处理记录。原记录已保留，仍可核对引文。")
    static let stale = Problem("处理记录已有变化，请重新核对。")
}

/// A decision is relevant to exactly one reviewed pair. The private file
/// contains no title, path, source passage, quote, client or task identifier.
struct MaintenanceJournal: Sendable {
    private typealias Rule = MaintenancePolicy
    private struct Decision: Codable, Sendable {
        let key: Data
        let date: Date
    }
    private struct Archive: Codable {
        let schema: Int
        let records: [Decision]
    }
    private var dates = [Data: Date]()
    private var baseline: Data?
    private(set) var issue: String?

    init(home: URL) {
        do {
            guard let data = try LocalArchiveFile<Rule>(home: home).read() else { return }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            guard archive.schema == Rule.schema, archive.records.count <= Rule.maxItems else { throw Rule.unavailable }
            for row in archive.records {
                guard row.key.count == SHA256.byteCount, (Date.distantPast ... Date.distantFuture).contains(row.date),
                      dates.updateValue(row.date, forKey: row.key) == nil else { throw Rule.unavailable }
            }
            baseline = data
        } catch {
            issue = Rule.unavailable.message
            dates.removeAll()
            Policy.logger.error("Maintenance decisions unavailable, archive retained")
        }
    }

    static func key(_ item: CitationFinding, cache: CitationCache) -> Data? {
        guard item.id.location >= .zero, item.state != .limited, item.link.note.stable, case .available = item.link.resolution,
              let source = cache.sourceVersions[item.link.citation.source], source.count == SHA256.byteCount,
              let owner = cache.notes[item.id.note] else { return nil }
        var sha = SHA256()
        sha.update(data: Data(item.id.note.link.utf8))
        sha.update(data: Data(item.link.citation.source.link.utf8))
        // A second mount of the same IDs and bytes must not inherit decisions.
        sha.update(data: Data(SHA256.hash(data: Data(owner.version.root.absoluteString.utf8))))
        sha.update(data: Data(owner.version.mode.rawValue.utf8))
        sha.update(data: owner.version.content)
        sha.update(data: source)
        withUnsafeBytes(of: UInt64(item.id.location).bigEndian) { sha.update(bufferPointer: $0) }
        return Data(sha.finalize())
    }

    func date(_ key: Data) -> Date? { dates[key] }

    func verify(_ item: CitationFinding) throws {
        guard case .available(let source) = item.link.resolution else { throw CitationPolicy.stale }
        for snapshot in [item.link.note, source] {
            try Task.checkCancellation()
            let entry = snapshot.entry
            guard let disk = try? LibraryStore.loadSelection(at: entry.library.root, ids: [entry.doc.id]),
                  disk.id == entry.id.library, disk.documents.count == 1, let doc = disk.documents.first,
                  snapshot.matches(Entry(library: disk, mode: entry.mode, doc: doc)) else { throw CitationPolicy.stale }
        }
    }

    mutating func toggle(_ key: Data, in home: URL) throws {
        guard issue == nil, key.count == SHA256.byteCount else { throw Rule.unavailable }
        var next = dates
        if next.removeValue(forKey: key) == nil {
            if next.count >= Rule.maxItems, let oldest = next.min(by: { $0.value < $1.value }) {
                next[oldest.key] = nil
            }
            next[key] = Date()
        }
        let archive = Archive(schema: Rule.schema, records: next.map { Decision(key: $0.key, date: $0.value) })
        let data = try JSONEncoder().encode(archive)
        try LocalArchiveFile<Rule>(home: home).publish(data, replacing: baseline)
        baseline = data
        dates = next
        Policy.logger.info("Local maintenance decision saved")
    }
}
