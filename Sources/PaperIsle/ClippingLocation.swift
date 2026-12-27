import Foundation
import CryptoKit
import OSLog
import IsleCore

enum LocationPolicy: LocalArchivePolicy {
    static let file = "clipping-locations.json"
    static let schema = 1
    static let maxBytes = Policy.maxBatchBytes
    static let context = 48
    static let candidates = 24
    static let historyDepth = 5
    static let stale = Problem("本机定位记录已有改动，请重新核对。原摘录已保留。")
    static let unavailable = Problem("无法读写本机定位记录，已保留原文件和摘录。")
    static let invalid = Problem("定位范围或来源无效，请重新选择原文。")
    static let log = Logger(subsystem: Policy.subsystem, category: "clipping-locations")

    static func fingerprint(_ item: Clipping) throws -> Data {
        var copy = item
        copy.note = ""
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(copy)))
    }
}

/// This is local evidence only. No surrounding text travels with a clipping,
/// a task snapshot, an exported note or a shared library.
struct ClippingLocation: Codable, Equatable, Sendable {
    enum Method: String, Codable, Sendable { case captured, confirmed }
    let target: Clipping
    let before: String
    let after: String
    let digest: Data
    let method: Method

    init(_ item: Clipping, in entry: Entry, page: ReadingPage, method: Method) throws {
        try item.validate()
        let selection = NSRange(location: item.offset, length: item.quote.utf16.count)
        guard item.key == entry.id, item.sourceID == page.sourceID, item.modified == entry.doc.modified,
              CitationDocument(entry: entry).stable,
              let content = ClippingAnchor.Content(entry, page), let range = content.indices(selection),
              content.permits(selection), page.text[range].utf8.elementsEqual(item.quote.utf8)
        else { throw LocationPolicy.invalid }
        if let anchor = item.pdfAnchor {
            let map = try PDFReadingMap(entry: entry, page: page)
            guard try map.locate(anchor, quote: item.quote, locator: item.locator) == selection
            else { throw PDFTextAnchor.invalid }
        }
        var copy = item
        copy.note = ""
        target = copy
        self.method = method
        guard let context = content.surroundings(selection) else { throw LocationPolicy.invalid }
        before = context.before
        after = context.after
        digest = Data(SHA256.hash(data: Data(page.text.utf8)))
        try validate()
    }

    func validate() throws {
        try target.validate()
        let limit = LocationPolicy.context
        guard target.note.isEmpty, target.quote == target.quote.clean, digest.count == SHA256.byteCount,
              [before, after].allSatisfy({ $0.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size &&
                  $0.count <= limit && !$0.utf8.contains(.zero) }) else { throw LocationPolicy.invalid }
    }
}

struct ClippingBinding: Codable, Equatable, Sendable {
    let id: UUID
    let original: Data
    let current: ClippingLocation
    let previous: ClippingLocation?

    func validate() throws {
        guard original.count == SHA256.byteCount,
              previous == nil || current.method == .confirmed else { throw LocationPolicy.invalid }
        for location in [current, previous].compactMap({ $0 }) {
            try location.validate()
            guard location.target.id == id else { throw LocationPolicy.invalid }
            if location.method == .captured, try LocationPolicy.fingerprint(location.target) != original {
                throw LocationPolicy.invalid
            }
        }
    }
}

@MainActor
final class ClippingLocationStore {
    private typealias Rule = LocationPolicy
    private struct Archive: Codable {
        let schema: Int
        let rows: [ClippingBinding]
    }

    private let home: URL
    private var baseline: Data?
    private var rows = [UUID: ClippingBinding]()
    private(set) var issue: String?

    init(home: URL) {
        self.home = home
        do {
            guard let bytes = try LocalArchiveFile<Rule>(home: home).read() else { return }
            let archive = try JSONDecoder().decode(Archive.self, from: bytes)
            guard archive.schema == Rule.schema, archive.rows.count <= ClippingPolicy.maxItems else { throw Rule.invalid }
            for row in archive.rows {
                try row.validate()
                guard rows.updateValue(row, forKey: row.id) == nil else { throw Rule.invalid }
            }
            baseline = bytes
        } catch {
            rows.removeAll()
            issue = Rule.unavailable.message
            Rule.log.error("Location archive unavailable, writes disabled")
        }
    }

    func binding(_ item: Clipping) -> ClippingBinding? {
        guard let row = rows[item.id], (try? Rule.fingerprint(item)) == row.original,
              row.current.target.key.library == item.key.library,
              row.previous.map({ $0.target.key.library == item.key.library }) ?? true else { return nil }
        return row
    }

    func set(_ location: ClippingLocation, for item: Clipping, expected: ClippingBinding?,
             live: [Clipping], locked: LocalArchiveFile<LocationPolicy>? = nil) throws {
        guard rows[item.id] == expected, binding(item) == expected,
              live.contains(item), location.target.key.library == item.key.library,
              location.method == .confirmed || expected == nil else { throw Rule.stale }
        let row = ClippingBinding(id: item.id, original: try Rule.fingerprint(item),
                                  current: location, previous: expected?.current)
        try row.validate()
        try commit(id: item.id, value: row, live: live, locked: locked)
    }

    func undo(_ item: Clipping, expected: ClippingBinding, live: [Clipping],
              locked: LocalArchiveFile<LocationPolicy>) throws {
        guard live.contains(item), binding(item) == expected, expected.current.method == .confirmed else {
            throw Rule.stale
        }
        let prior = expected.previous.map {
            ClippingBinding(id: item.id, original: expected.original, current: $0, previous: nil)
        }
        try commit(id: item.id, value: prior, live: live, locked: locked)
    }

    // The primary file is already staged and checked under the same home lock.
    // Remove private context first. Even a stale window with no cached row
    // must notice a new binding before it can report a successful deletion.
    func removeLocked(_ id: UUID, directory: Int32, publish: () throws -> Void) throws {
        guard issue == nil else { throw Rule.unavailable }
        let file = try LocalArchiveFile<Rule>(home: home, matchingLockedDirectory: directory)
        guard try file.read() == baseline else { throw Rule.stale }
        guard rows[id] != nil, let old = baseline else { return try publish() }
        var next = rows
        next[id] = nil
        let data = try JSONEncoder().encode(Archive(schema: Rule.schema, rows: Array(next.values)))
        try file.replaceLocked(data, replacing: old)
        do { try publish() }
        catch {
            do { try file.replaceLocked(old, replacing: data) }
            catch {
                issue = Rule.unavailable.message
                Rule.log.error("Location rollback failed, original clipping retained")
                throw Rule.unavailable
            }
            throw error
        }
        baseline = data
        rows = next
    }

    private func commit(id: UUID, value: ClippingBinding?, live: [Clipping],
                        locked: LocalArchiveFile<Rule>?) throws {
        guard issue == nil else { throw Rule.unavailable }
        let keys = Set(live.map(\.id))
        var next = rows.filter { keys.contains($0.key) }
        next[id] = value
        guard next.count <= ClippingPolicy.maxItems else { throw Rule.invalid }
        let bytes = try JSONEncoder().encode(Archive(schema: Rule.schema, rows: Array(next.values)))
        guard bytes.count <= Rule.maxBytes else { throw Rule.unavailable }
        if let locked {
            try locked.replaceLocked(bytes, replacing: baseline)
        } else {
            try LocalArchiveFile<Rule>(home: home).publish(bytes, replacing: baseline)
        }
        baseline = bytes
        rows = next
        Rule.log.info("Local locations saved, count \(next.count, privacy: .public)")
    }
}
