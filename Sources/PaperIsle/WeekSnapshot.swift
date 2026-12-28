import Foundation
import IsleCore

enum WeekPolicy {
    static let calendar = PlanPolicy.calendar
    static let prior = -1, next = 1
    static let notSaved = Problem("请先保存周快照，再生成复盘周报。")
    static let maxWeeks = 520
    static let maxEntries = PlanPolicy.maxItems * 5
    static let full = Problem("周复盘已达容量上限，请清理不再需要的快照。")
    static let invalid = Problem("周复盘数据无效，已保留原文件。")
    static let invalidStart = Problem("请选择有效的周一。")
    static let taskConflict = Problem("本次排期中的任务已变更。草稿仍保留，请撤回冲突的调整或取消勾选后再载入。")
    static let noteConflict = Problem("同一栏复盘文字也被其他窗口修改。草稿仍保留，请先复制自己的文字，再重新打开周复盘核对。")
    private static let dateFormat = "%04d-%02d-%02d"
    private static let dateLength = 10
    private static let separator: Character = "-"
    private static let componentCount = 3

    static func validate(_ start: Date) throws {
        try PlanPolicy.validateDate(start)
        guard calendar.component(.weekday, from: start) == PlanPolicy.monday,
              calendar.startOfDay(for: start) == start else { throw invalidStart }
    }

    static func shift(_ start: Date, by weeks: Int) -> Date? {
        guard (try? validate(start)) != nil, weeks.magnitude <= UInt(maxWeeks),
              let date = calendar.date(byAdding: .weekOfYear, value: weeks, to: start),
              (try? validate(date)) != nil else { return nil }
        return date
    }

    // Store civil week keys so a time zone change cannot move a saved Monday into Sunday.
    static func key(_ date: Date) -> String { key(date, calendar: calendar) }

    static func key(_ date: Date, calendar: Calendar) -> String {
        String(format: dateFormat, calendar.component(.year, from: date),
               calendar.component(.month, from: date), calendar.component(.day, from: date))
    }

    static func decode(_ value: String) throws -> Date {
        guard value.utf8.count == dateLength else { throw invalidStart }
        let parts = value.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == componentCount, let year = Int(parts[0]), let month = Int(parts[1]),
              let day = Int(parts[2]), let result = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              key(result) == value else { throw invalidStart }
        try validate(result)
        return result
    }
}

struct WeekNotes: Codable, Equatable, Sendable {
    var summary = ""
    var problems = ""
    var improvements = ""

    enum Field: String, CaseIterable, Sendable {
        case summary = "工作总结", problems = "遇到的问题", improvements = "改进事项"

        var key: WritableKeyPath<WeekNotes, String> {
            switch self {
            case .summary: \.summary
            case .problems: \.problems
            case .improvements: \.improvements
            }
        }

        func validate(_ text: String, allowEmpty: Bool) throws {
            try PlanPolicy.check(text, rawValue, limit: PlanPolicy.maxNote, lines: true, empty: allowEmpty)
        }
    }

    /// Keep independent edits, but never choose between competing versions of a field.
    func merging(original: Self, latest: Self) throws -> Self {
        try validate()
        var result = latest
        for field in Field.allCases {
            let key = field.key
            let value = self[keyPath: key], before = original[keyPath: key]
            guard value != before else { continue }
            guard latest[keyPath: key] == before || latest[keyPath: key] == value else {
                throw WeekPolicy.noteConflict
            }
            result[keyPath: key] = value
        }
        return result
    }

    func validate() throws {
        for field in Field.allCases {
            try field.validate(self[keyPath: field.key], allowEmpty: true)
        }
    }
}

enum WeekDelay: String, Codable, Sendable {
    case none, moved, late, overdue
    var label: String {
        switch self {
        case .none: return ""
        case .moved: return "延后排期"
        case .late: return "晚完成"
        case .overdue: return "已逾期"
        }
    }
}

/// Keep only the fields used in a review. Source text, remote identifiers,
/// task notes, attachments and the text of move reasons stay in the live plan.
struct WeekEntry: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let title: String
    let origin: PlanOrigin
    let status: PlanStatus
    let extra: Bool
    let project: PlanFacet?
    let tags: [PlanFacet]
    let day: Int
    let moveCount: Int
    let durationDays: Int?
    let delay: WeekDelay

    var unfinished: Bool { status == .todo || status == .doing }

    fileprivate init(_ item: PlanItem, planned: Date, start: Date, at: Date,
                     catalog: OmniCatalog?, settings: PlanCapacitySettings) throws {
        let cal = WeekPolicy.calendar
        guard let offset = cal.dateComponents([.day], from: start, to: cal.startOfDay(for: planned)).day,
              (0..<PlanPolicy.weekDays).contains(offset) else { throw WeekPolicy.invalid }
        id = item.reviewIdentity
        title = item.title
        origin = item.origin
        status = item.status
        extra = item.extra
        project = item.project
        tags = item.tags
        day = offset
        // A missing duration in a legacy snapshot represents the start day only.
        let span = GanttScheduleSpan.resolve(for: item, planned: planned, catalog: catalog, settings: settings)
        durationDays = span.flatMap {
            $0.durationDays > 1 ? min($0.durationDays, PlanCapacitySettings.durationDaysRange.upperBound) : nil
        }
        moveCount = item.moves.lazy.filter { $0.from != nil }.count
        let goal = item.completionTarget ?? planned
        func afterGoal(_ date: Date) -> Bool {
            cal.compare(date, to: goal, toGranularity: .day) == .orderedDescending
        }
        if item.status == .cancelled { delay = .none }
        else if let done = item.completed, afterGoal(done) { delay = .late }
        else if item.status != .done && (afterGoal(at) || item.due.map({ $0 < at }) == true) { delay = .overdue }
        else if afterGoal(planned) { delay = .moved }
        else { delay = .none }
    }

    fileprivate func validate() throws {
        guard (0..<PlanPolicy.weekDays).contains(day), (0...PlanPolicy.moveLimit(for: origin)).contains(moveCount),
              durationDays.map(PlanCapacitySettings.durationDaysRange.contains) ?? true,
              status != .cancelled || delay == .none, delay != .late || status == .done,
              delay != .overdue || unfinished, tags.count <= PlanPolicy.maxTags,
              Set(tags.map(\.id)).count == tags.count else { throw WeekPolicy.invalid }
        try PlanPolicy.check(title, "任务名", limit: PlanPolicy.maxTitle)
        try project?.validate()
        for tag in tags { try tag.validate() }
    }
}

struct WeekTotals: Equatable, Sendable {
    private(set) var total = 0, finished = 0, unplanned = 0, extras = 0
    private(set) var open = 0, delayed = 0, cancelled = 0
    // The historical list includes cancellations. Workload and completion
    // statistics use only the other rows, including on older decoded snapshots.
    var occurrences: Int { total + unplanned }
    var entryCount: Int { occurrences + cancelled }
    var fraction: Double { total == .zero ? .zero : Double(finished) / Double(total) }
    var rate: String { PlanStats.rate(finished: finished, total: total) }

    init(_ entries: [WeekEntry] = []) {
        for entry in entries { record(entry) }
    }

    mutating func record(_ entry: WeekEntry) {
        guard entry.status.countsAsWork else {
            cancelled += 1
            return
        }
        if entry.extra {
            unplanned += 1
            if entry.status == .done { extras += 1 }
        } else {
            total += 1
            if entry.status == .done { finished += 1 }
        }
        if entry.unfinished { open += 1 }
        if entry.delay != .none { delayed += 1 }
    }
}

struct WeekSnapshot: Identifiable, Codable, Equatable, Sendable {
    let start: Date
    let savedAt: Date
    let entries: [WeekEntry]
    let stats: WeekTotals
    var notes: WeekNotes
    var id: String { WeekPolicy.key(start) }
    private enum CodingKeys: String, CodingKey { case start, savedAt, entries, notes }

    private init(start: Date, savedAt: Date, entries: [WeekEntry], notes: WeekNotes) {
        self.start = start
        self.savedAt = savedAt
        self.entries = entries
        self.notes = notes
        self.stats = WeekTotals(entries)
    }

    static func capture(items: [PlanItem], start: Date, at: Date, catalog: OmniCatalog? = nil,
                        settings: PlanCapacitySettings = .init()) throws -> Self {
        try WeekPolicy.validate(start)
        try PlanPolicy.validateDate(at)
        guard items.count <= PlanPolicy.maxItems, let end = WeekPolicy.calendar.date(byAdding: .weekOfYear, value: 1, to: start)
        else { throw WeekPolicy.invalid }
        var entries = [WeekEntry]()
        var ids = Set<UUID>(), reviewIDs = Set<UUID>()
        for item in items where !item.missing {
            try Task.checkCancellation()
            guard let date = item.planned else { continue }
            try PlanPolicy.validateDate(date)
            guard date >= start, date < end else { continue }
            try item.validate()
            guard ids.insert(item.id).inserted, reviewIDs.insert(item.reviewIdentity).inserted else {
                throw WeekPolicy.invalid
            }
            entries.append(try WeekEntry(item, planned: date, start: start, at: at, catalog: catalog, settings: settings))
        }
        entries.sort { $0.day < $1.day }
        return Self(start: start, savedAt: at, entries: entries, notes: WeekNotes())
    }

    func removingRemote() -> Self {
        guard entries.contains(where: { $0.origin == .omniFocus }) else { return self }
        return Self(start: start, savedAt: savedAt, entries: entries.filter { $0.origin != .omniFocus }, notes: notes)
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .start)
        try fields.encode(savedAt, forKey: .savedAt)
        try fields.encode(entries, forKey: .entries)
        try fields.encode(notes, forKey: .notes)
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let start = try WeekPolicy.decode(fields.decode(String.self, forKey: .start))
        let savedAt = try fields.decode(Date.self, forKey: .savedAt)
        let notes = try fields.decode(WeekNotes.self, forKey: .notes)
        try PlanPolicy.validateDate(savedAt)
        try notes.validate()
        var records = try fields.nestedUnkeyedContainer(forKey: .entries)
        guard (records.count ?? .zero) <= PlanPolicy.maxItems else { throw WeekPolicy.full }
        var entries = [WeekEntry]()
        var ids = Set<UUID>()
        while !records.isAtEnd {
            guard entries.count < PlanPolicy.maxItems else { throw WeekPolicy.full }
            let entry = try records.decode(WeekEntry.self)
            try entry.validate()
            guard ids.insert(entry.id).inserted, (entries.last?.day ?? .zero) <= entry.day else {
                throw WeekPolicy.invalid
            }
            entries.append(entry)
        }
        self.init(start: start, savedAt: savedAt, entries: entries, notes: notes)
    }
}
