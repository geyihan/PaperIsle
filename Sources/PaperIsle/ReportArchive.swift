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
        case period(PeriodDraft)
    }
    var id = UUID()
    var saved = Date.now
    let context: ReportContext
    let source: ReportSourceStamp
    var content: Content
    var composition: String?
    // Retained for comparison only. Export must always regenerate from the active source.
    var snapshot: String?
    var layout: ReportLayout?

    var requiresCurrentSchema: Bool {
        if case .delivery(let draft) = content {
            return draft.team.layout != nil || draft.external.layout != nil
        }
        return layout != nil || context.kind.periodUnit != nil
    }

    var deliveryAudience: DeliveryDraft.Audience? {
        guard case .delivery(let draft) = content else { return nil }
        return draft.audience
    }

    var manual: String {
        switch content {
        case .daily(let draft):
            return [draft.derivedSummary ? "" : draft.summary, draft.options.upcomingNote]
                .filter { !$0.isEmpty }.joined(separator: PlanReport.Format.paragraph)
        case .weekly(let draft): return draft.summary
        case .period(let draft): return draft.summary
        case .delivery(let draft):
            return draft.selection.summary
        }
    }

    func validate() throws {
        try PlanPolicy.validateDate(saved)
        try context.validate()
        try source.validate()
        try layout?.validate()
        if layout != nil, composition != nil || deliveryAudience != nil { throw ReportPolicy.invalid }
        if let layout, layout.audience != (deliveryAudience ?? .team) { throw ReportPolicy.invalid }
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
        case .period(let draft):
            guard source.links == nil, composition == nil || context.kind == .retrospective else { throw ReportPolicy.invalid }
            try draft.validate(for: context.kind)
        case .delivery(let draft):
            guard context.kind == .project, composition == nil, source.links != nil else { throw ReportPolicy.invalid }
            try draft.validate()
        }
    }
}

extension ReportJournal {
    var visibleHistory: [ReportEntry] {
        history.filter { $0.deliveryAudience == current.deliveryAudience }
    }

    var latestManual: String {
        ([current] + visibleHistory.reversed()).first { !$0.manual.clean.isEmpty }?.manual ?? ""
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
                guard let bytes = try File(home: home, record: id).read() else { throw ReportPolicy.stale }
                let digest = ReportSourceStamp.digest(bytes)
                if let known = Self.cache.lookup(id, digest: digest) {
                    entries.append(known)
                } else {
                    let book = try decode(bytes, id)
                    let row = Listing(id: id, revision: book.revision, context: book.current.context,
                                      saved: book.current.saved, versions: book.visibleHistory.count, schema: book.schema)
                    Self.cache.insert(row)
                    entries.append(row)
                }
            } catch { unreadable += 1 }
        }
        return (entries.sorted { $0.saved > $1.saved }, unreadable)
    }

    // Re-read the private file on every listing. Reuse only the metadata of an
    // already validated byte-for-byte match. Opening and deletion revalidate.
    private static let cache = ListingCache()
    private final class ListingCache: @unchecked Sendable {
        private let lock = NSLock()
        private var rows = [UUID: Listing]()

        func lookup(_ id: UUID, digest: Data) -> Listing? {
            lock.lock()
            defer { lock.unlock() }
            guard let row = rows[id], row.revision.digest == digest else { return nil }
            return row
        }

        func insert(_ row: Listing) {
            lock.lock()
            defer { lock.unlock() }
            if rows.count >= ReportPolicy.maxReports, rows[row.id] == nil { rows.removeAll() }
            rows[row.id] = row
        }
    }

    struct Listing: Identifiable, Sendable {
        let id: UUID
        let revision: ReportJournal.Revision
        let context: ReportContext
        let saved: Date
        let versions: Int
        var schema = ReportPolicy.legacy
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

    func save(_ entry: ReportEntry, id: UUID, expected: ReportJournal.Revision?, checkpoint: Bool,
              validateBeforeWrite: (() throws -> Void)? = nil) throws -> ReportJournal {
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
            try checkCapacity(id: book.id, bytes: data.count)
            // Recheck external inputs after waiting for the lock. The callback
            // must only read snapshots and must not reacquire this archive lock.
            try validateBeforeWrite?()
            // Staging and syncing can take time. Take the independent settings
            // lease only for a guarded publication, after staging. Keep it
            // through rename, including when a schema upgrade forks the draft.
            var lease: LocalExclusiveLock?
            defer { withExtendedLifetime(lease) {} }
            let finalCheck: (() throws -> Void)? = validateBeforeWrite.map { check in
                {
                    let held = try SettingsWriteLease.acquire(home: home)
                    lease = held
                    try check()
                    try SettingsWriteLease.check(held, home: home)
                }
            }
            if id == book.id {
                try file.replaceLocked(data, replacing: bytes, validateBeforeRename: finalCheck)
            } else {
                guard let bytes else { throw ReportPolicy.stale }
                try file.forkLocked(data, record: book.id, baseline: bytes, validateBeforeRename: finalCheck)
            }
        }
        book.bind(to: data)
        ReportPolicy.log.info("Saved local report, checkpoint=\(checkpoint, privacy: .public)")
        return book
    }

    func recheck(id: UUID, expected: ReportJournal.Revision, plan: Data) throws -> ReportJournal {
        let file = try File(home: home, record: id)
        guard let bytes = try file.read() else { throw ReportPolicy.stale }
        let previous = try decode(bytes, id)
        guard previous.revision == expected else { throw ReportPolicy.stale }
        let entry = try previous.current.rechecked(plan: plan)
        var book = try ReportJournal(id: UUID(), current: entry)
        let data = try JSONEncoder().encode(book)
        guard data.count <= ReportPolicy.maxBytes else { throw ReportPolicy.full }
        try file.exclusively(retryDelays: DraftPolicy.lockRetryMicroseconds) {
            try checkCapacity(id: book.id, bytes: data.count)
            try file.forkLocked(data, record: book.id, baseline: bytes)
        }
        book.bind(to: data)
        ReportPolicy.log.info("Rechecked local report in a separate draft")
        return book
    }

    func remove(id: UUID, expected: ReportJournal.Revision) throws {
        let file = try File(home: home, record: id)
        guard let data = try file.read(), try decode(data, id).revision == expected else { throw ReportPolicy.stale }
        try file.exclusively { try file.removeLocked(replacing: data) }
        ReportPolicy.log.info("Removed local report and versions")
    }
}
