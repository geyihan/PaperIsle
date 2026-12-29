import Foundation
import IsleCore

enum PlanWorkPolicy {
    static let secondsPerMinute = FocusTimerMath.secondsPerMinute
    static let millisecondsPerSecond = 1_000
    static let maxMinutes = PlanCapacitySettings.actualMinutesRange.upperBound
    static let maxSeconds = maxMinutes * secondsPerMinute
    static let maxMilliseconds = maxSeconds * millisecondsPerSecond
    // Bound both nested decoding and the archive-wide index independently of JSON size.
    static let maxSpansPerSession = 2_048, maxSessionsPerItem = 4_096, maxSpansPerItem = 32_768
    static let maxSessions = 131_072, maxSpans = 262_144
    static let full = Problem("实际用时记录过多，已保留原记录。")
    static let tooLong = Problem("每项任务的实际用时累计不能超过 \(maxMinutes) 分钟。")
    static let invalid = Problem("实际用时记录无效或与累计值不符，请核对原记录。")
    static let interval = Problem("实际用时至少一秒，补录须为整秒，分段须按时间先后排列。")
    static let overlap = Problem("这段时间已记入实际用时，不能重复计时。")
    static let duplicate = Problem("同一条计时记录已用于其他任务或内容已变化，未重复保存。")
    static let missing = Problem("找不到要撤销的实际用时记录，请重新打开任务。")

    static func legacySeconds(_ minutes: Int) throws -> Int {
        guard (.zero...maxMinutes).contains(minutes) else { throw invalid }
        return minutes * secondsPerMinute
    }

    static func milliseconds(_ date: Date) -> Int? {
        guard date.timeIntervalSinceReferenceDate.isFinite, date >= PlanPolicy.earliest, date <= PlanPolicy.latest
        else { return nil }
        return Int(exactly: (date.timeIntervalSinceReferenceDate * Double(millisecondsPerSecond)).rounded())
    }
}

enum PlanWorkFormat {
    static func duration(_ seconds: Int) -> String {
        let (minutes, remainder) = max(.zero, seconds).quotientAndRemainder(dividingBy: PlanWorkPolicy.secondsPerMinute)
        if remainder == .zero { return PlanTimeModel.formatMinutes(minutes) }
        let (hours, rest) = minutes.quotientAndRemainder(dividingBy: PlanClock.minutesPerHour)
        let prefix = hours > .zero ? "\(hours)h" : ""
        let middle = rest > .zero ? "\(rest)m" : ""
        return "\(prefix)\(middle)\(remainder)s"
    }
}

/// Absolute instants. A pause is a gap between spans, never part of their duration.
struct PlanWorkSpan: Codable, Equatable, Sendable {
    private typealias P = PlanWorkPolicy
    let start: Date
    let end: Date

    var milliseconds: Int { (try? checkedMilliseconds()) ?? .zero }
    var seconds: Int { milliseconds / P.millisecondsPerSecond }

    fileprivate func checkedMilliseconds() throws -> Int {
        guard let first = P.milliseconds(start), let last = P.milliseconds(end), last > first
        else { throw P.interval }
        guard last - first <= P.maxMilliseconds else { throw P.tooLong }
        return last - first
    }

    func validate() throws { _ = try checkedMilliseconds() }

    /// Each boundary is measured from session elapsed time, carrying partial
    /// seconds across pauses and local midnight without moving any timestamps.
    fileprivate func seconds(in interval: DateInterval, carry: Int) -> Int {
        guard start < interval.end, end > interval.start,
              let origin = P.milliseconds(start), let first = P.milliseconds(max(start, interval.start)),
              let last = P.milliseconds(min(end, interval.end)), last > first else { return .zero }
        let lower = (carry + first - origin) / P.millisecondsPerSecond
        let upper = (carry + last - origin) / P.millisecondsPerSecond
        return upper - lower
    }
}

struct PlanWorkSession: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case focus, manual }
    let id: UUID
    let kind: Kind
    let spans: [PlanWorkSpan]
    /// Only an old paused focus draft may have elapsed seconds without timestamps.
    let undatedSeconds: Int

    init(id: UUID = UUID(), kind: Kind, spans: [PlanWorkSpan], undatedSeconds: Int = .zero) {
        self.id = id
        self.kind = kind
        self.spans = spans
        self.undatedSeconds = undatedSeconds
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        kind = try fields.decode(Kind.self, forKey: .kind)
        undatedSeconds = try fields.decode(Int.self, forKey: .undatedSeconds)
        var rows = try fields.nestedUnkeyedContainer(forKey: .spans)
        let limit = PlanWorkPolicy.maxSpansPerSession
        guard (rows.count ?? .zero) <= limit else { throw PlanWorkPolicy.full }
        var values = [PlanWorkSpan]()
        while !rows.isAtEnd {
            guard values.count < limit else { throw PlanWorkPolicy.full }
            values.append(try rows.decode(PlanWorkSpan.self))
        }
        spans = values
        try validate()
    }

    var seconds: Int { (try? checkedSeconds()) ?? .zero }
    func validate() throws { _ = try checkedSeconds() }

    fileprivate func checkedSeconds() throws -> Int {
        typealias P = PlanWorkPolicy
        guard spans.count <= P.maxSpansPerSession else { throw P.full }
        guard (.zero...P.maxSeconds).contains(undatedSeconds),
              kind == .focus || undatedSeconds == .zero,
              !spans.isEmpty || undatedSeconds > .zero else { throw P.invalid }
        var total = undatedSeconds * P.millisecondsPerSecond
        var previousEnd: Date?
        for span in spans {
            let length = try span.checkedMilliseconds()
            guard kind == .focus || length.isMultiple(of: P.millisecondsPerSecond) else { throw P.interval }
            if let previousEnd, span.start < previousEnd { throw P.overlap }
            total += length
            guard total <= P.maxMilliseconds else { throw P.tooLong }
            previousEnd = span.end
        }
        guard total >= P.millisecondsPerSecond else { throw P.interval }
        return total / P.millisecondsPerSecond
    }
}

struct PlanWorkLog: Codable, Equatable, Sendable {
    private typealias P = PlanWorkPolicy
    let legacyMinutes: Int
    var sessions: [PlanWorkSession]

    init(legacyMinutes: Int = .zero, sessions: [PlanWorkSession] = []) {
        self.legacyMinutes = legacyMinutes
        self.sessions = sessions
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        legacyMinutes = try fields.decode(Int.self, forKey: .legacyMinutes)
        _ = try P.legacySeconds(legacyMinutes)
        var rows = try fields.nestedUnkeyedContainer(forKey: .sessions)
        guard (rows.count ?? .zero) <= P.maxSessionsPerItem else { throw P.full }
        sessions = []
        var remaining = P.maxSpansPerItem
        while !rows.isAtEnd {
            guard sessions.count < P.maxSessionsPerItem else { throw P.full }
            let session = try rows.decode(PlanWorkSession.self)
            remaining -= session.spans.count
            guard remaining >= .zero else { throw P.full }
            sessions.append(session)
        }
    }

    var totalSeconds: Int { (try? checkedSeconds()) ?? .zero }

    var undatedSeconds: Int {
        guard let legacy = try? P.legacySeconds(legacyMinutes), sessions.count <= P.maxSessionsPerItem
        else { return .zero }
        var total = legacy
        for session in sessions {
            guard (.zero...(P.maxSeconds - total)).contains(session.undatedSeconds) else { return .zero }
            total += session.undatedSeconds
        }
        return total
    }

    /// Only dated spans contribute to a day or week. Use the caller's actual
    /// calendar interval, including the shorter and longer days around DST.
    func seconds(in interval: DateInterval) -> Int {
        guard interval.start.timeIntervalSinceReferenceDate.isFinite,
              interval.end.timeIntervalSinceReferenceDate.isFinite, interval.start < interval.end,
              sessions.count <= P.maxSessionsPerItem else { return .zero }
        var total = Int.zero, remaining = P.maxSpansPerItem
        for session in sessions {
            remaining -= session.spans.count
            guard remaining >= .zero, session.spans.count <= P.maxSpansPerSession else { return .zero }
            guard let first = session.spans.first, let last = session.spans.last,
                  first.start < interval.end, last.end > interval.start else { continue }
            var carry = Int.zero
            for span in session.spans {
                if span.start >= interval.end { break }
                total += span.seconds(in: interval, carry: carry)
                guard total <= P.maxSeconds else { return .zero }
                carry = (carry + span.milliseconds) % P.millisecondsPerSecond
            }
        }
        return total
    }

    private func checkedSeconds() throws -> Int {
        guard sessions.count <= P.maxSessionsPerItem else { throw P.full }
        var total = try P.legacySeconds(legacyMinutes)
        var remaining = P.maxSpansPerItem
        for session in sessions {
            remaining -= session.spans.count
            guard remaining >= .zero else { throw P.full }
            total += try session.checkedSeconds()
            guard total <= P.maxSeconds else { throw P.tooLong }
        }
        return total
    }

    fileprivate func projectedMinutes() throws -> Int? {
        let whole = try checkedSeconds() / P.secondsPerMinute
        return whole > .zero ? whole : nil
    }

    /// One person, one timeline, including tasks hidden by filters. Index each
    /// span separately so another task can use a pause. Adjacent ends are legal.
    static func validate(_ items: [PlanItem]) throws {
        guard items.count <= PlanPolicy.maxItems else { throw P.full }
        var ids = Set<UUID>()
        var spans = [PlanWorkSpan]()
        for item in items {
            if let minutes = item.actualMinutes, !PlanCapacitySettings.actualMinutesRange.contains(minutes) {
                throw P.invalid
            }
            guard let log = item.workLog else { continue }
            guard !log.sessions.isEmpty, try log.projectedMinutes() == item.actualMinutes else { throw P.invalid }
            for session in log.sessions {
                guard ids.count < P.maxSessions, session.spans.count <= P.maxSpans - spans.count else { throw P.full }
                guard ids.insert(session.id).inserted else { throw P.duplicate }
                spans.append(contentsOf: session.spans)
            }
        }
        spans.sort { $0.start < $1.start }
        for (first, second) in zip(spans, spans.dropFirst()) where second.start < first.end {
            throw P.overlap
        }
    }
}

extension PlanItem {
    var actualSeconds: Int {
        if let workLog { return workLog.totalSeconds }
        return (try? PlanWorkPolicy.legacySeconds(actualMinutes ?? .zero)) ?? .zero
    }

    func validateWorkLog() throws {
        if workLog == nil {
            if let actualMinutes, !PlanCapacitySettings.actualMinutesRange.contains(actualMinutes) {
                throw PlanWorkPolicy.invalid
            }
            return
        }
        try PlanWorkLog.validate([self])
    }

    mutating func recordWork(_ session: PlanWorkSession) throws {
        try validateWorkLog()
        var log = workLog ?? PlanWorkLog(legacyMinutes: actualMinutes ?? .zero)
        if let existing = log.sessions.first(where: { $0.id == session.id }) {
            guard session == existing else { throw PlanWorkPolicy.duplicate }
            return
        }
        log.sessions.append(session)
        try applyWorkLog(log)
    }

    mutating func removeWork(_ id: UUID) throws {
        try validateWorkLog()
        guard var log = workLog, let index = log.sessions.firstIndex(where: { $0.id == id })
        else { throw PlanWorkPolicy.missing }
        log.sessions.remove(at: index)
        try applyWorkLog(log)
        progressLog?.detach(id)
    }

    /// A failure must leave both the precise log and its legacy projection unchanged.
    private mutating func applyWorkLog(_ log: PlanWorkLog) throws {
        var candidate = self
        candidate.actualMinutes = try log.projectedMinutes()
        candidate.workLog = log.sessions.isEmpty ? nil : log
        try candidate.validateWorkLog()
        self = candidate
    }
}
