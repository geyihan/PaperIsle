import Foundation
import OSLog
import IsleCore

/// A saved, dynamic planner filter. This is separate from SmartRule, which
/// searches knowledge-base entries rather than plan tasks.
struct PlannerSmartView: Codable, Hashable, Identifiable, Sendable {
    struct Application: Equatable, Sendable {
        let target: Target
        let filter: PlanFilter
        let onlyUnfinished: Bool
    }
    enum Target: String, Codable, CaseIterable, Identifiable, Sendable {
        case calendar, taskBoard, quadrants

        var id: Self { self }
        var label: String {
            switch self {
            case .calendar: "计划中心"
            case .taskBoard: "看板"
            case .quadrants: "四象限"
            }
        }
    }

    enum DateRule: String, Codable, CaseIterable, Identifiable, Sendable {
        case today, currentWeek, currentMonth, unscheduled, review

        var id: Self { self }
        var label: String {
            switch self {
            case .today: "今天"
            case .currentWeek: "本周"
            case .currentMonth: "本月"
            case .unscheduled: "未排期"
            case .review: "复盘"
            }
        }

        func filter(now: Date) throws -> PlanFilter {
            try PlanPolicy.validateDate(now)
            let focus = PlanPolicy.calendar.startOfDay(for: now)
            switch self {
            case .today:
                return PlanFilter(scope: .day, focus: focus)
            case .currentWeek:
                return PlanFilter(scope: .week, focus: focus)
            case .currentMonth:
                return PlanFilter(scope: .month, focus: focus)
            case .unscheduled:
                return PlanFilter(scope: .unscheduled, focus: focus)
            case .review:
                return PlanFilter(scope: .review, focus: focus)
            }
        }
    }

    enum Validation: Error, Equatable {
        case invalidID
        case invalidName
        case invalidQuery
        case invalidCombination
        case invalidDate
    }

    let id: UUID
    var name: String
    var target: Target
    var dateRule: DateRule
    var source: PlanOrigin?
    var onlyUnfinished: Bool
    var showCancelled: Bool
    var hideUnavailable: Bool
    var boardQuery: String
    var quadrantQuery: String
    var quadrantRailQuery: String

    private enum CodingKeys: String, CodingKey {
        case id, name, target, dateRule, source, onlyUnfinished, showCancelled, hideUnavailable
        case boardQuery, quadrantQuery, quadrantRailQuery
    }

    init(id: UUID = UUID(), name: String, target: Target = .calendar,
         dateRule: DateRule = .today, source: PlanOrigin? = nil,
         onlyUnfinished: Bool = false, showCancelled: Bool = false,
         hideUnavailable: Bool = false, boardQuery: String = "",
         quadrantQuery: String = "", quadrantRailQuery: String = "") {
        self.id = id
        self.name = name
        self.target = target
        self.dateRule = dateRule
        self.source = source
        self.onlyUnfinished = onlyUnfinished
        self.showCancelled = showCancelled
        self.hideUnavailable = hideUnavailable
        self.boardQuery = boardQuery
        self.quadrantQuery = quadrantQuery
        self.quadrantRailQuery = quadrantRailQuery
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        target = try values.decode(Target.self, forKey: .target)
        dateRule = try values.decode(DateRule.self, forKey: .dateRule)
        source = try values.decodeIfPresent(PlanOrigin.self, forKey: .source)
        onlyUnfinished = try values.decodeIfPresent(Bool.self, forKey: .onlyUnfinished) ?? false
        showCancelled = try values.decodeIfPresent(Bool.self, forKey: .showCancelled) ?? false
        hideUnavailable = try values.decodeIfPresent(Bool.self, forKey: .hideUnavailable) ?? false
        boardQuery = try values.decodeIfPresent(String.self, forKey: .boardQuery) ?? ""
        quadrantQuery = try values.decodeIfPresent(String.self, forKey: .quadrantQuery) ?? ""
        quadrantRailQuery = try values.decodeIfPresent(String.self, forKey: .quadrantRailQuery) ?? ""
    }

    func validate() throws {
        do {
            try PlanPolicy.check(name, "智能视图名称", limit: PlannerSmartViewStore.Policy.maxName)
        } catch {
            throw Validation.invalidName
        }
        guard !(onlyUnfinished && showCancelled), !(onlyUnfinished && dateRule == .review) else {
            throw Validation.invalidCombination
        }
        guard validQuery(boardQuery), validQuery(quadrantQuery), validQuery(quadrantRailQuery) else {
            throw Validation.invalidQuery
        }
    }

    private func validQuery(_ value: String) -> Bool {
        value.count <= PlannerSmartViewStore.Policy.maxQuery &&
            !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// Resolves relative dates at application time, so the view continues to
    /// mean “今天” or “本周” after a relaunch or a day rollover.
    func filter(now: Date = .now) throws -> PlanFilter {
        try validate()
        var result = try dateRule.filter(now: now)
        result.source = source
        result.showCancelled = showCancelled
        result.hideUnavailable = hideUnavailable
        return result
    }

    func application(now: Date = .now) throws -> Application {
        .init(target: target, filter: try filter(now: now), onlyUnfinished: onlyUnfinished)
    }
}

struct PlannerSmartViewStore {
    enum ArchivePolicy: LocalArchivePolicy {
        static let file = "planner-smart-views.json"
        static let schema = 1
        static let maxBytes = 128 * 1024
        static let unavailable = Problem("无法安全写入或读取智能视图。")
        static let stale = Problem("智能视图已变化，未覆盖原文件。")
        static let requiresPrivateMode = true
    }

    enum Policy {
        static let file = ArchivePolicy.file
        static let schema = ArchivePolicy.schema
        static let maxBytes = ArchivePolicy.maxBytes
        static let maxName = PlanPolicy.maxFacet
        static let maxQuery = PlanPolicy.maxTitle
        static let maxCollection = 64
        static let log = Logger(subsystem: "PaperIsle", category: "PlannerSmartView")
    }

    struct Archive: Codable, Equatable, Sendable {
        let schema: Int
        let views: [PlannerSmartView]

        init(views: [PlannerSmartView], schema: Int = Policy.schema) {
            self.schema = schema
            self.views = views
        }
    }

    enum Validation: Error, Equatable {
        case schema
        case oversized
        case invalid
        case duplicateName
        case missingView
    }

    let home: URL

    init(home: URL) { self.home = home }

    var url: URL { home.appendingPathComponent(Policy.file, isDirectory: false) }

    /// A corrupt or unavailable archive is ignored. It is never rewritten as
    /// an empty archive by a read operation.
    func load() -> [PlannerSmartView] {
        do {
            let archive = try LocalArchiveFile<ArchivePolicy>(home: home)
            guard let data = try archive.read() else { return [] }
            let value = try JSONDecoder().decode(Archive.self, from: data)
            try validate(value)
            return value.views
        } catch {
            Policy.log.debug("Planner smart views ignored: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    func save(_ views: [PlannerSmartView]) throws {
        let value = Archive(views: views)
        try validate(value)
        let data = try JSONEncoder().encode(value)
        guard data.count <= Policy.maxBytes else { throw Validation.oversized }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let archive = try LocalArchiveFile<ArchivePolicy>(home: home)
        let baseline = try archive.read()
        try archive.publish(data, replacing: baseline)
    }

    func upserting(_ view: PlannerSmartView, into current: [PlannerSmartView]) throws -> [PlannerSmartView] {
        try view.validate()
        var next = current
        if let index = next.firstIndex(where: { $0.id == view.id }) {
            next[index] = view
        } else {
            next.append(view)
        }
        try validate(Archive(views: next))
        return next
    }

    func removing(id: UUID, from current: [PlannerSmartView]) throws -> [PlannerSmartView] {
        guard current.contains(where: { $0.id == id }) else { throw Validation.missingView }
        let next = current.filter { $0.id != id }
        try validate(Archive(views: next))
        return next
    }

    private func validate(_ value: Archive) throws {
        guard value.schema == Policy.schema else { throw Validation.schema }
        guard value.views.count <= Policy.maxCollection else { throw Validation.invalid }
        var names = Set<String>()
        var ids = Set<UUID>()
        for view in value.views {
            try view.validate()
            guard ids.insert(view.id).inserted else { throw Validation.invalid }
            let key = Self.nameKey(view.name)
            guard names.insert(key).inserted else { throw Validation.duplicateName }
        }
    }

    static func nameKey(_ name: String) -> String {
        name.clean.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}
