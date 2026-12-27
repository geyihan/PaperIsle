import CryptoKit
import Foundation
import IsleCore
import OSLog

enum MaterialReviewPolicy: LocalArchivePolicy {
    static let file = "material-reviews.json"
    static let schema = 1
    static let maxBytes = 8 * Policy.mebibyte
    static let maxRecords = 4096
    static let documentBytes = 2 * Policy.mebibyte
    static let batchBytes = 96 * Policy.mebibyte
    static let textBytes = 32 * 1024
    static let maxLines = 256
    static let unavailable = Problem("无法读写本机资料核对记录。已保留原文件，请检查目录权限和文件版本。")
    static let stale = Problem("任务、资料或核对记录已变化，请刷新后重试。")
    static let full = Problem("本机核对记录已达上限。请停止跟踪不再需要的资料，或取消保留旧正文。")
    static let limited = Problem("资料超过本次核对上限，请缩小范围或直接打开原文。")
    static let privateOnly = Problem("仅可为个人库保留限额内的旧正文。")
}

struct MaterialVersion: Codable, Equatable, Sendable {
    private typealias Rule = MaterialReviewPolicy
    let title: Data
    let body: Data
    let sources: Data
    let lines: [Data]?
    var identity: Data { Self.digest(title + body + sources) }

    static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func split(_ body: String) -> [String]? {
        guard body.utf8.count <= Rule.textBytes else { return nil }
        // Treat CRLF as one newline and bound allocation even for mostly blank documents.
        let lines = body.split(maxSplits: Rule.maxLines, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return lines.count <= Rule.maxLines ? lines.map(String.init) : nil
    }

    private static func hashes(_ body: String) -> [Data]? {
        split(body)?.map { digest(Data($0.utf8)) }
    }

    init(_ entry: Entry, remaining: inout Int) throws {
        let doc = entry.doc
        let initial = min(Rule.documentBytes, remaining)
        var allowance = initial
        // A late oversized segment must not return work already done to the batch.
        defer { remaining -= initial - allowance }
        func field(_ value: String) throws -> Data {
            try Task.checkCancellation()
            // Account for framing as well, including empty attachment fields.
            let size = value.utf8.count + SHA256.byteCount
            guard size <= allowance else { throw Rule.limited }
            allowance -= size
            return Self.digest(Data(value.utf8))
        }
        title = try field(doc.title)
        body = try field(doc.body)
        var attachments = SHA256()
        for source in doc.sources {
            var sha = SHA256()
            for value in [source.id.uuidString, source.name, source.digest] {
                sha.update(data: try field(value))
            }
            for segment in source.segments {
                sha.update(data: try field(segment.locator))
                sha.update(data: try field(segment.text))
            }
            attachments.update(data: Data(sha.finalize()))
        }
        sources = Data(attachments.finalize())
        lines = Self.hashes(doc.body)
    }

    func validate(text: String?) throws {
        guard [title, body, sources].allSatisfy({ $0.count == SHA256.byteCount }) else { throw Rule.unavailable }
        if let lines {
            guard !lines.isEmpty, lines.count <= Rule.maxLines,
                  lines.allSatisfy({ $0.count == SHA256.byteCount }) else { throw Rule.unavailable }
        }
        if let text {
            guard let lines, text.utf8.count <= Rule.textBytes, Self.digest(Data(text.utf8)) == body
            else { throw Rule.unavailable }
            if Self.hashes(text) != lines {
                // Before release, schema 1 split on LF alone. Accept a verified
                // old snapshot without treating its separator bytes as an edit.
                let legacy = text.components(separatedBy: "\n")
                guard legacy.count == lines.count, legacy.map({ Self.digest(Data($0.utf8)) }) == lines
                else { throw Rule.unavailable }
            }
        }
    }
}

struct MaterialReviewJournal: Sendable {
    private typealias Rule = MaterialReviewPolicy
    struct Record: Codable, Sendable {
        let key: Data
        let version: MaterialVersion
        let date: Date
        let text: String?
    }
    private struct Archive: Codable {
        let schema: Int
        let records: [Record]
    }
    private var records = [Data: Record]()
    private var baseline: Data?
    var count: Int { records.count }

    init(home: URL) throws {
        do {
            guard let data = try LocalArchiveFile<Rule>(home: home).read() else { return }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            guard archive.schema == Rule.schema, archive.records.count <= Rule.maxRecords else { throw Rule.unavailable }
            for row in archive.records {
                try Task.checkCancellation()
                try PlanPolicy.validateDate(row.date)
                try row.version.validate(text: row.text)
                guard row.key.count == SHA256.byteCount, records.updateValue(row, forKey: row.key) == nil
                else { throw Rule.unavailable }
            }
            baseline = data
        } catch is CancellationError { throw CancellationError() }
        catch {
            Policy.logger.error("Material review journal unavailable, archive retained")
            throw Rule.unavailable
        }
    }

    static func key(_ link: MaterialReviewIndex.Link, _ entry: Entry) throws -> Data {
        guard entry.id == link.key, entry.mode != .example, CitationDocument(entry: entry).stable
        else { throw Rule.stale }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try MaterialVersion.digest(encoder.encode([MaterialVersion.digest(encoder.encode(link)),
            MaterialVersion.digest(Data(entry.library.root.absoluteString.utf8)), Data(entry.mode.rawValue.utf8)]))
    }

    func record(_ key: Data, mode: AccessMode) throws -> Record? {
        let row = records[key]
        guard row?.text == nil || mode == .local else { throw Rule.unavailable }
        return row
    }

    func check(home: URL) throws {
        guard try LocalArchiveFile<Rule>(home: home).read() == baseline else { throw Rule.stale }
    }

    @MainActor func monitor(home: URL) async throws {
        try await LocalArchiveFile<Rule>.monitor(home: home, allowMissing: baseline == nil) {
            try check(home: home)
        }
    }

    enum Change: Sendable {
        case confirm(MaterialReviewIndex.Link, Entry, keepText: Bool)
        case remove(Data)
        case clear
    }

    func prepare(_ change: Change) throws -> Data {
        var next = records
        switch change {
        case .confirm(let link, let entry, let keep):
            let key = try Self.key(link, entry)
            var budget = Rule.documentBytes
            let version = try MaterialVersion(entry, remaining: &budget)
            guard !keep || (entry.mode == .local && version.lines != nil) else { throw Rule.privateOnly }
            next[key] = Record(key: key, version: version, date: Date(), text: keep ? entry.doc.body : nil)
        case .remove(let key):
            guard next.removeValue(forKey: key) != nil else { throw Rule.stale }
        case .clear: next.removeAll()
        }
        guard next.count <= Rule.maxRecords else { throw Rule.full }
        let data = try JSONEncoder().encode(Archive(schema: Rule.schema, records: Array(next.values)))
        guard data.count <= Rule.maxBytes else { throw Rule.full }
        return data
    }

    func publish(_ prepared: Data, home: URL, checking: () throws -> Void = {}) throws {
        try Task.checkCancellation()
        let file = try LocalArchiveFile<Rule>(home: home)
        try file.exclusively {
            try checking()
            try Task.checkCancellation()
            try file.replaceLocked(prepared, replacing: baseline)
        }
        Policy.logger.info("Local material review journal saved")
    }
}
