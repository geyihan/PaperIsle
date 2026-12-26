import Foundation
import IsleCore
import OSLog

extension ReportPolicy: LocalArchivePolicy, LocalizedError {
    static let file = ".report.json"
    static let maxReports = 128
    static let maxTotalBytes = 256 * Policy.mebibyte
    static let maxBytes = 24 * Policy.mebibyte
    static let delay = Duration.milliseconds(650)
    static let unavailable = Problem("报告归档无法安全读写，原文件已保留。")
    var errorDescription: String? { "报告版本或内容无效，已停止覆盖。" }
    static let stale = Problem("其他窗口已修改或删除这份报告。当前输入仍在，请另存新稿。")
    static let full = Problem("报告存储已达上限，请先导出保留并清理旧稿。")
    static let log = Logger(subsystem: Policy.subsystem, category: "report-archive")
}

struct ReportEntry: Codable, Sendable, Identifiable {
    enum Content: Codable, Equatable, Sendable {
        case daily(WorkDayDraft)
        case weekly(WorkWeekDraft)
        case delivery(DeliveryDraft)
    }
    var id = UUID()
    var saved = Date.now
    let context: ReportContext
    let source: ReportSourceStamp
    let content: Content
    var composition: String?
    // Retained for comparison only. Export must always regenerate from the active source.
    var snapshot: String?

    var manual: String {
        switch content {
        case .daily(let draft):
            return [draft.derivedSummary ? "" : draft.summary, draft.options.upcomingNote]
                .filter { !$0.isEmpty }.joined(separator: PlanReport.Format.paragraph)
        case .weekly(let draft): return draft.summary
        case .delivery(let draft):
            return [(DeliveryDraft.Audience.external, draft.external.summary), (.team, draft.team.summary)]
                .compactMap { audience, text in text.isEmpty ? nil : audience.rawValue + PlanReport.Format.newline + text }
                .joined(separator: PlanReport.Format.paragraph)
        }
    }

    func validate() throws {
        try PlanPolicy.validateDate(saved)
        try context.validate()
        try source.validate()
        if let composition { try AppleWritingPolicy.validateInput(composition) }
        if let snapshot {
            guard snapshot.count <= Policy.maxNote, !snapshot.clean.isEmpty else { throw ReportPolicy.invalid }
            try MarkdownPolicy.validate(snapshot)
        }
        switch content {
        case .daily(let draft):
            guard (source.links != nil) == draft.options.includeLinks, context.kind == .day, context.date == draft.date,
                  !draft.options.includePending || context.filter.folderID != nil,
                  draft.options.excludedUpcoming.count <= PlanPolicy.maxItems else { throw ReportPolicy.invalid }
            try WorkDayReport.validateSummary(draft.summary)
            try WorkDayReport.validateUpcomingNote(draft.options.upcomingNote)
        case .weekly(let draft):
            guard (source.links != nil) == draft.includeLinks, context.kind == .week, context.date == draft.start,
                  draft.reportFolders == context.folders,
                  (draft.highlights?.count ?? .zero) <= PlanPolicy.maxItems else { throw ReportPolicy.invalid }
            try WorkWeekReport.validateSummary(draft.summary)
        case .delivery(let draft):
            guard context.kind == .project, composition == nil, source.links != nil else { throw ReportPolicy.invalid }
            try draft.validate()
        }
    }
}

struct ReportArchive: Sendable {
    private typealias File = LocalArchiveFile<ReportPolicy>
    let home: URL

    private func ids() throws -> [UUID] {
        _ = try File(home: home)
        let names = try FileManager.default.contentsOfDirectory(atPath: home.path)
        var ids = [UUID]()
        for name in names where name.hasSuffix(ReportPolicy.file) {
            let stem = String(name.dropLast(ReportPolicy.file.count))
            guard let id = UUID(uuidString: stem), id.uuidString == stem else { continue }
            guard ids.count < ReportPolicy.maxReports else { throw ReportPolicy.full }
            ids.append(id)
        }
        return ids
    }

    func list() throws -> (entries: [Listing], unreadable: Int) {
        var entries = [Listing]()
        var unreadable = 0
        for id in try ids() {
            try Task.checkCancellation()
            do {
                let book = try read(id)
                entries.append(Listing(id: id, revision: book.revision, context: book.current.context,
                                       saved: book.current.saved, versions: book.history.count))
            } catch { unreadable += 1 }
        }
        return (entries.sorted { $0.saved > $1.saved }, unreadable)
    }

    struct Listing: Identifiable, Sendable {
        let id: UUID
        let revision: ReportJournal.Revision
        let context: ReportContext
        let saved: Date
        let versions: Int
    }

    private func decode(_ bytes: Data, _ id: UUID) throws -> ReportJournal {
        var book = try JSONDecoder().decode(ReportJournal.self, from: bytes)
        guard book.id == id else { throw ReportPolicy.invalid }
        try book.validate()
        book.bind(to: bytes)
        return book
    }

    func read(_ id: UUID) throws -> ReportJournal {
        guard let data = try File(home: home, record: id).read() else { throw ReportPolicy.stale }
        return try decode(data, id)
    }

    private func checkCapacity(id: UUID, bytes: Int) throws {
        let reports = try ids()
        guard reports.count < ReportPolicy.maxReports || reports.contains(id) else { throw ReportPolicy.full }
        var remaining = ReportPolicy.maxTotalBytes - bytes
        for other in reports where other != id {
            let url = home.appendingPathComponent(other.uuidString + ReportPolicy.file)
            let info = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = info[.size] as? NSNumber, (0...remaining).contains(size.intValue) else {
                throw ReportPolicy.full
            }
            remaining -= size.intValue
        }
    }

    func save(_ entry: ReportEntry, id: UUID, expected: ReportJournal.Revision?, checkpoint: Bool) throws -> ReportJournal {
        let file = try File(home: home, record: id)
        let bytes = try file.read()
        var book: ReportJournal
        if let bytes {
            book = try decode(bytes, id)
            guard book.revision == expected else { throw ReportPolicy.stale }
            try book.replace(entry, checkpoint: checkpoint)
        } else {
            guard expected == nil else { throw ReportPolicy.stale }
            book = try ReportJournal(id: id, current: entry)
        }
        let data = try JSONEncoder().encode(book)
        guard data.count <= ReportPolicy.maxBytes else { throw ReportPolicy.full }
        try file.exclusively(retryDelays: DraftPolicy.lockRetryMicroseconds) {
            try checkCapacity(id: id, bytes: data.count)
            try file.replaceLocked(data, replacing: bytes)
        }
        book.bind(to: data)
        ReportPolicy.log.info("Saved local report, checkpoint=\(checkpoint, privacy: .public)")
        return book
    }

    func remove(id: UUID, expected: ReportJournal.Revision) throws {
        let file = try File(home: home, record: id)
        guard let data = try file.read(), try decode(data, id).revision == expected else { throw ReportPolicy.stale }
        try file.exclusively { try file.removeLocked(replacing: data) }
        ReportPolicy.log.info("Removed local report and versions")
    }
}
