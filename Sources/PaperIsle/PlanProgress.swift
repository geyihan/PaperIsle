import Foundation
import IsleCore

enum PlanProgressPolicy {
    static let entryLimit = PlanWorkPolicy.maxSessionsPerItem
    static let totalLimit = PlanWorkPolicy.maxSessions
    static let textLimit = PlanPolicy.maxNote
    static let single = 1
    static let summary = "本次完成", next = "下一步"
    static let invalid = Problem("进展记录无效，原有记录已保留。")
    static let empty = Problem("请填写本次进展、下一步或补录实际用时。")
    static let full = Problem("进展记录已达容量上限，原有记录已保留。")
    static let immutable = Problem("请在「记录进展」中单独修改进展。")
    static let stale = Problem("当前任务已变更或无法写入进展，请重新核对。")
    static let changedTime = Problem("只能补录已经结束的一次实际用时。")
}

/// A note belongs to one execution. Historical reservations retain their
/// original metadata, but never add work seconds or calendar occupancy.
struct PlanProgress: Codable, Equatable, Identifiable, Sendable {
    private typealias P = PlanProgressPolicy
    let id: UUID
    let date: Date
    let summary: String
    let next: String
    let sessionID: UUID?
    var reviewedPart: PlanSchedulePart? = nil

    /// Only the explicit non-execution disposition has no summary. These
    /// entries stay visible in history without taking over "continue".
    var isMissedReservationNote: Bool { reviewedPart != nil && summary.isEmpty }

    static func checkText(_ summary: String, _ next: String) throws {
        try PlanPolicy.check(summary, P.summary, limit: P.textLimit, lines: true, empty: true)
        try PlanPolicy.check(next, P.next, limit: P.textLimit, lines: true, empty: true)
    }

    func validate() throws {
        try PlanPolicy.validateDate(date)
        try Self.checkText(summary, next)
        guard summary == summary.clean, next == next.clean,
              !summary.isEmpty || !next.isEmpty else { throw P.invalid }
        if let reviewedPart {
            let slot = try reviewedPart.reviewedInterval()
            guard date >= slot.start, date <= slot.end,
                  !isMissedReservationNote || sessionID == nil else { throw P.invalid }
        }
    }

    /// The note appears once on the last day worked, even if the interval
    /// ended exactly at midnight. Work allocation still uses the original spans.
    static func date(for session: PlanWorkSession) throws -> Date {
        guard session.kind == .manual, session.spans.count == P.single,
              let end = session.spans.last?.end else { throw P.changedTime }
        guard PlanPolicy.calendar.startOfDay(for: end) == end else { return end }
        return lastInstant(before: end)
    }

    static func lastInstant(before end: Date) -> Date {
        end.addingTimeInterval(-TimeInterval(P.single) / TimeInterval(PlanWorkPolicy.millisecondsPerSecond))
    }
}

struct PlanProgressLog: Codable, Equatable, Sendable {
    private typealias P = PlanProgressPolicy
    private(set) var entries: [PlanProgress]
    var containsPartReview: Bool { entries.contains { $0.reviewedPart != nil } }

    init(entries: [PlanProgress]) { self.entries = entries }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        var rows = try fields.nestedUnkeyedContainer(forKey: .entries)
        guard (rows.count ?? .zero) <= P.entryLimit else { throw P.full }
        entries = []
        while !rows.isAtEnd {
            guard entries.count < P.entryLimit else { throw P.full }
            let entry = try rows.decode(PlanProgress.self)
            try entry.validate()
            entries.append(entry)
        }
        guard !entries.isEmpty else { throw P.invalid }
    }

    func validate(workLog: PlanWorkLog?, item: PlanItem? = nil) throws {
        guard !entries.isEmpty, entries.count <= P.entryLimit else { throw P.invalid }
        var ids = Set<UUID>(), links = [UUID:PlanProgress]()
        var reviewed = Set<UUID>()
        var previous = Date.distantPast
        for entry in entries {
            try entry.validate()
            guard entry.date >= previous else { throw P.invalid }
            previous = entry.date
            guard ids.insert(entry.id).inserted else { throw P.invalid }
            if let original = entry.reviewedPart {
                guard item?.origin != .omniFocus, reviewed.insert(original.id).inserted else { throw P.invalid }
            }
            if let session = entry.sessionID {
                guard links.updateValue(entry, forKey: session) == nil else { throw P.invalid }
            }
        }
        if !reviewed.isEmpty, let live = item?.scheduleParts,
           live.contains(where: { reviewed.contains($0.id) }) { throw P.invalid }
        if !links.isEmpty {
            for session in workLog?.sessions ?? [] {
                if let linked = links.removeValue(forKey: session.id) {
                    // A move to another time zone must not make an earlier
                    // midnight allocation invalid or shift the recorded day.
                    guard session.kind == .manual, session.spans.count == P.single,
                          let span = session.spans.last,
                          linked.date == span.end || linked.date == PlanProgress.lastInstant(before: span.end)
                    else { throw P.invalid }
                    if let original = linked.reviewedPart {
                        let slot = try original.reviewedInterval()
                        guard slot.start <= span.start, span.end <= slot.end,
                              span.seconds < original.minutes * PlanWorkPolicy.secondsPerMinute
                        else { throw P.invalid }
                    }
                }
            }
            guard links.isEmpty else { throw P.invalid }
        }
    }

    mutating func detach(_ sessionID: UUID) {
        guard let index = entries.firstIndex(where: { $0.sessionID == sessionID }) else { return }
        let entry = entries[index]
        entries[index] = PlanProgress(id: entry.id, date: entry.date, summary: entry.summary,
                                      next: entry.next, sessionID: nil, reviewedPart: entry.reviewedPart)
    }
}

extension PlanItem {
    var latestProgress: PlanProgress? { progressLog?.entries.last { !$0.isMissedReservationNote } }
}

struct PlanProgressRequest: Identifiable, Sendable {
    private typealias P = PlanProgressPolicy
    let id = UUID()
    let item: PlanItem
    let version: UUID

    private static func acceptsProgress(_ project: OmniCatalog.Project) -> Bool {
        project.status != .done && project.status != .dropped
    }

    /// An absent project must not pass just because it isn't listed as closed.
    static func eligibleProjectIDs(in catalog: OmniCatalog?) -> Set<String> {
        guard let catalog else { return [] }
        return Set(catalog.projects.lazy.filter(acceptsProgress).map(\.id))
    }

    /// For lists, pass the projection's precomputed set of eligible projects.
    /// Commits always re-evaluate the actual catalog, never a display cache.
    static func eligible(_ item: PlanItem, omniEnabled: Bool, catalog: OmniCatalog?,
                         eligibleProjects: Set<String>? = nil) -> Bool {
        guard item.status.countsAsWork, !item.missing else { return false }
        guard item.origin == .omniFocus else { return true }
        guard omniEnabled, let catalog, ExistingTaskLink.canAttach(item, catalog: catalog) else { return false }
        guard let project = item.project else { return true }
        if let eligibleProjects { return eligibleProjects.contains(project.id) }
        guard let record = catalog.projects.first(where: { $0.id == project.id }) else { return false }
        return acceptsProgress(record)
    }

    func applying(summary: String, next: String, session: PlanWorkSession?, editing: UUID?, now: Date,
                  reviewedPart: PlanSchedulePart? = nil) throws -> PlanItem {
        try PlanPolicy.validateDate(now)
        try PlanProgress.checkText(summary, next)
        let summary = summary.clean, next = next.clean
        var rows = item.progressLog?.entries ?? []
        var candidate = item
        if let editing {
            guard session == nil, let index = rows.firstIndex(where: { $0.id == editing }) else { throw P.invalid }
            guard !summary.isEmpty || !next.isEmpty else { throw P.empty }
            let original = rows[index]
            guard reviewedPart == nil, original.reviewedPart == nil else { throw P.immutable }
            rows[index] = .init(id: original.id, date: original.date, summary: summary,
                                next: next, sessionID: original.sessionID)
        } else {
            var date = now
            if let reviewedPart {
                let slot = try reviewedPart.reviewedInterval()
                guard item.origin != .omniFocus, slot.end <= now else { throw P.invalid }
                date = PlanProgress.lastInstant(before: slot.end)
            }
            if let session {
                try session.validate()
                guard let span = session.spans.last, span.end <= now else { throw P.changedTime }
                guard item.workLog?.sessions.contains(where: { $0.id == session.id }) != true else {
                    throw PlanWorkPolicy.duplicate
                }
                date = try PlanProgress.date(for: session)
                try candidate.recordWork(session)
            }
            if summary.isEmpty && next.isEmpty {
                guard session != nil else { throw P.empty }
                return candidate
            }
            guard rows.count < P.entryLimit else { throw P.full }
            guard !rows.contains(where: { $0.id == id }) else { throw P.invalid }
            let entry = PlanProgress(id: id, date: date, summary: summary, next: next, sessionID: session?.id,
                                     reviewedPart: reviewedPart)
            // Backfilling an old interval must not displace newer progress.
            let index = rows.firstIndex(where: { $0.date > date }) ?? rows.endIndex
            rows.insert(entry, at: index)
        }
        candidate.progressLog = PlanProgressLog(entries: rows)
        try candidate.progressLog?.validate(workLog: candidate.workLog)
        return candidate
    }
}
