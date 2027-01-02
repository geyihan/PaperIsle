import Foundation
import IsleCore
import OSLog

fileprivate enum PeriodPolicy: LocalArchivePolicy {
    static let file = "project-periods.json"
    static let requiresPrivateMode = true
    static let maxBytes = 4 * 1024 * 1024
    static let maxRecords = 2_000
    static let schema = 1
    static let logCategory = "project-period-archive"
    static let noteField = "复盘备注"
    static let unavailable = Problem("项目周期记录暂时无法访问。")
    static let stale = Problem("项目周期记录已被其他操作更新，请刷新后重试。")
    static let invalid = Problem("项目周期记录格式无效或已损坏。")
    static let tooLarge = Problem("项目周期记录超出大小上限。")
    static let badProject = Problem("项目标识无效。")
    static let badRange = Problem("项目周期日期无效，起止须在 1 到 \(ProjectPeriodArchive.maxDays) 天内。")
    static let badZone = Problem("系统时区已变化，请重新读取项目周期记录。")
}

fileprivate struct Day: Codable, Equatable, Sendable {
    let year: Int
    let month: Int
    let day: Int
}

fileprivate struct StoredRecord: Codable, Sendable {
    let id: UUID
    let projectID: String
    let start: Day
    let end: Day
    let note: String?
    let savedAt: Date
}

fileprivate struct Payload: Codable, Sendable {
    let schema: Int
    let records: [StoredRecord]
}

struct ProjectPeriodArchive: Sendable {
    static let maxDays = 3660
    static let maxNote = 2000
    private static let log = Logger(subsystem: Policy.subsystem, category: PeriodPolicy.logCategory)

    struct Record: Identifiable, Sendable {
        let id: UUID
        fileprivate let projectID: String
        let start: Date
        let end: Date
        let note: String?
        let savedAt: Date
    }

    struct Snapshot: Sendable {
        fileprivate let bytes: Data?
        fileprivate let directoryID: LocalArchiveFile<PeriodPolicy>.DirectoryID
        fileprivate let timeZone: TimeZone
        fileprivate let entries: [Record]

        func records(for projectID: String) -> [ProjectPeriodArchive.Record] {
            entries.reversed().filter { $0.projectID == projectID }
        }
    }

    private let home: URL

    init(home: URL) {
        self.home = home
    }

    func read() throws -> Snapshot {
        let file = try LocalArchiveFile<PeriodPolicy>(home: home)
        let zone = TimeZone.current
        let directory = try file.directoryID()
        let bytes = try file.read()
        guard try file.directoryID() == directory else {
            Self.log.error("read rejected: directory changed")
            throw PeriodPolicy.stale
        }
        guard TimeZone.current == zone else {
            Self.log.error("read rejected: timezone changed")
            throw PeriodPolicy.badZone
        }
        guard let bytes else {
            Self.log.info("period archive empty")
            return Snapshot(bytes: nil, directoryID: directory, timeZone: zone, entries: [])
        }
        let decoded = try Self.decode(bytes, calendar: Self.calendar(in: zone))
        Self.log.info("period archive read")
        return Snapshot(bytes: bytes, directoryID: directory, timeZone: zone, entries: decoded.entries)
    }

    func save(projectID: String, start: Date, end: Date, note: String?, replacing snapshot: Snapshot) throws -> Snapshot {
        let cleanNote = try Self.normalize(note)
        guard TaskLinkPolicy.validID(projectID), projectID != PlanProjection.unassigned else {
            Self.log.error("save rejected: invalid project id")
            throw PeriodPolicy.badProject
        }
        let startZone = TimeZone.current
        guard startZone == snapshot.timeZone else {
            Self.log.error("save rejected: timezone mismatch")
            throw PeriodPolicy.badZone
        }
        let cal = Self.calendar(in: startZone)
        let startDay = try Self.day(from: start, calendar: cal)
        let endDay = try Self.day(from: end, calendar: cal)
        let (startDate, endDate) = try Self.validateRange(startDay, endDay, calendar: cal)

        let file = try LocalArchiveFile<PeriodPolicy>(home: home)
        return try file.exclusively {
            let currentZone = TimeZone.current
            guard currentZone == snapshot.timeZone else {
                Self.log.error("save rejected: timezone changed")
                throw PeriodPolicy.badZone
            }
            let directory = try file.directoryID()
            guard directory == snapshot.directoryID else {
                Self.log.error("save rejected: directory mismatch")
                throw PeriodPolicy.stale
            }
            let currentBytes = try file.read()
            guard currentBytes == snapshot.bytes else {
                Self.log.error("save rejected: stale snapshot")
                throw PeriodPolicy.stale
            }
            let stored = try currentBytes.map { try Self.decode($0, calendar: Self.calendar(in: currentZone)).stored } ?? []
            if cleanNote == nil,
               let latest = stored.last(where: { $0.projectID == projectID }),
               latest.start == startDay, latest.end == endDay {
                Self.log.info("period archive unchanged")
                return snapshot
            }
            guard stored.count < PeriodPolicy.maxRecords else {
                Self.log.error("save rejected: record limit")
                throw PeriodPolicy.tooLarge
            }
            let entry = StoredRecord(id: UUID(), projectID: projectID, start: startDay, end: endDay, note: cleanNote, savedAt: Date())
            let encoded = try Self.encode(stored + [entry])
            try file.replaceLocked(encoded, replacing: snapshot.bytes) {
                guard TimeZone.current == currentZone else {
                    Self.log.error("replace aborted: timezone changed")
                    throw PeriodPolicy.badZone
                }
                guard try file.directoryID() == directory else {
                    Self.log.error("replace aborted: directory changed")
                    throw PeriodPolicy.stale
                }
            }
            let record = Record(id: entry.id, projectID: entry.projectID, start: startDate, end: endDate, note: entry.note, savedAt: entry.savedAt)
            Self.log.info("period archive saved")
            return Snapshot(bytes: encoded, directoryID: directory, timeZone: currentZone, entries: snapshot.entries + [record])
        }
    }

    private static func calendar(in zone: TimeZone) -> Calendar {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        return calendar
    }

    private static func normalize(_ note: String?) throws -> String? {
        guard let note else { return nil }
        try PlanPolicy.check(note, PeriodPolicy.noteField, limit: maxNote, lines: true, empty: true)
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func day(from date: Date, calendar: Calendar) throws -> Day {
        try PlanPolicy.validateDate(date)
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { throw PeriodPolicy.badRange }
        return Day(year: year, month: month, day: day)
    }

    private static func resolve(_ day: Day, calendar: Calendar) throws -> Date {
        guard (PlanPolicy.minYear...PlanPolicy.maxYear).contains(day.year),
              (1...12).contains(day.month), (1...31).contains(day.day),
              let date = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)) else {
            throw PeriodPolicy.badRange
        }
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == day.year, back.month == day.month, back.day == day.day else { throw PeriodPolicy.badRange }
        try PlanPolicy.validateDate(date)
        return date
    }

    private static func validateRange(_ start: Day, _ end: Day, calendar: Calendar) throws -> (Date, Date) {
        let startDate = try resolve(start, calendar: calendar)
        let endDate = try resolve(end, calendar: calendar)
        guard startDate <= endDate,
              let delta = calendar.dateComponents([.day], from: startDate, to: endDate).day,
              delta >= 0, delta < maxDays else {
            throw PeriodPolicy.badRange
        }
        return (startDate, endDate)
    }

    private static func decode(_ data: Data, calendar: Calendar) throws -> (stored: [StoredRecord], entries: [Record]) {
        guard data.count <= PeriodPolicy.maxBytes else {
            log.error("decode rejected: byte limit")
            throw PeriodPolicy.tooLarge
        }
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            log.error("decode failed")
            throw PeriodPolicy.invalid
        }
        guard payload.schema == PeriodPolicy.schema else {
            log.error("decode rejected: unsupported schema")
            throw PeriodPolicy.invalid
        }
        guard payload.records.count <= PeriodPolicy.maxRecords else {
            log.error("decode rejected: record limit")
            throw PeriodPolicy.tooLarge
        }
        var seen = Set<UUID>()
        var entries: [Record] = []
        entries.reserveCapacity(payload.records.count)
        for item in payload.records {
            guard seen.insert(item.id).inserted,
                  TaskLinkPolicy.validID(item.projectID), item.projectID != PlanProjection.unassigned,
                  item.savedAt.timeIntervalSinceReferenceDate.isFinite else {
                log.error("decode rejected: invalid record")
                throw PeriodPolicy.invalid
            }
            if let note = item.note {
                try PlanPolicy.check(note, PeriodPolicy.noteField, limit: maxNote, lines: true, empty: true)
                guard !note.isEmpty, note == note.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    log.error("decode rejected: invalid stored note")
                    throw PeriodPolicy.invalid
                }
            }
            let (startDate, endDate) = try validateRange(item.start, item.end, calendar: calendar)
            entries.append(Record(id: item.id, projectID: item.projectID, start: startDate, end: endDate, note: item.note, savedAt: item.savedAt))
        }
        return (payload.records, entries)
    }

    private static func encode(_ stored: [StoredRecord]) throws -> Data {
        let data: Data
        do {
            data = try JSONEncoder().encode(Payload(schema: PeriodPolicy.schema, records: stored))
        } catch {
            log.error("encode failed")
            throw PeriodPolicy.invalid
        }
        guard data.count <= PeriodPolicy.maxBytes else {
            log.error("encode rejected: byte limit")
            throw PeriodPolicy.tooLarge
        }
        return data
    }
}
